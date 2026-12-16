// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BasketToken} from "./BasketToken.sol";

/// @title BasketVault
/// @notice One vault holds the stock tokens of every Tickerpress basket, with accounting per basket.
///         Anyone can press (create) a basket of 2 to 8 allow-listed stock tokens with fixed units per
///         share. Shares are minted and redeemed in kind, so no price oracle is involved.
/// @dev    A single vault is deliberate: if stock tokens only move to approved wallets, only this
///         contract and the router need approval. Assumes allow-listed assets are plain ERC-20s that do
///         not rebase (splits are shown through a UI multiplier); fee-on-transfer tokens are rejected.
contract BasketVault is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MIN_ASSETS = 2;
    uint256 public constant MAX_ASSETS = 8;
    uint256 public constant MAX_CREATOR_FEE_BPS = 100; // 1.00%
    uint256 public constant MAX_PROTOCOL_FEE_BPS = 50; // 0.50%
    uint256 public constant MAX_NAME_BYTES = 40;
    uint256 public constant BPS = 10_000;
    /// @notice `units` are amounts of each asset backing this many shares (one whole share).
    uint256 public constant SHARE_UNIT = 1e18;

    struct Basket {
        BasketToken token;
        address creator;
        uint16 creatorFeeBps;
        uint64 createdAt;
        address[] assets;
        uint256[] units;
    }

    Basket[] private _baskets;

    /// @notice basketId => asset => amount of the asset that backs that basket.
    mapping(uint256 => mapping(address => uint256)) public holdings;
    /// @notice recipient => asset => amount whose redemption transfer failed and can be claimed.
    mapping(address => mapping(address => uint256)) public owed;
    /// @notice asset => holdings plus owed amounts across all baskets. Never skimmable.
    mapping(address => uint256) public accounted;

    mapping(address => bool) public isAssetAllowed;
    /// @notice keccak256 of the upper-case ticker => taken.
    mapping(bytes32 => bool) public symbolTaken;
    mapping(address => uint256) private _idPlusOne;

    address public feeRecipient;
    uint256 public protocolFeeBps = 10; // 0.10%
    uint256 public pressFee = 0.001 ether;
    bool public mintPaused;

    event BasketCreated(
        uint256 indexed basketId,
        address indexed token,
        address indexed creator,
        string name,
        string symbol,
        uint256 creatorFeeBps
    );
    /// @notice Emitted right after {BasketCreated} with what one whole share holds.
    event BasketComposition(uint256 indexed basketId, address[] assets, uint256[] units);
    event Minted(
        uint256 indexed basketId,
        address indexed caller,
        address indexed to,
        uint256 shares,
        uint256 sharesOut,
        uint256 creatorFee,
        uint256 protocolFee
    );
    event Redeemed(
        uint256 indexed basketId,
        address indexed caller,
        address indexed to,
        uint256 shares,
        uint256 sharesBurned,
        uint256 creatorFee,
        uint256 protocolFee
    );
    event TransferDeferred(address indexed to, address indexed asset, uint256 amount);
    event Claimed(address indexed account, address indexed asset, address to, uint256 amount);
    event Skimmed(address indexed token, address indexed to, uint256 amount);
    event AssetAllowed(address indexed asset, bool allowed);
    event FeeRecipientSet(address indexed feeRecipient);
    event ProtocolFeeSet(uint256 bps);
    event PressFeeSet(uint256 fee);
    event MintPausedSet(bool paused);
    event SymbolReserved(string symbol);
    event CreatorTransferred(uint256 indexed basketId, address indexed previousCreator, address indexed newCreator);

    error ZeroAddress();
    error ZeroShares();
    error WrongPressFee(uint256 sent, uint256 required);
    error PressFeeTransferFailed();
    error InvalidAssetCount(uint256 count);
    error LengthMismatch();
    error InvalidName();
    error InvalidSymbol();
    error SymbolTaken(string symbol);
    error AssetNotAllowed(address asset);
    error DuplicateAsset(address asset);
    error ZeroUnits(address asset);
    error FeeTooHigh(uint256 bps);
    error UnknownBasket(uint256 basketId);
    error NotABasketToken(address token);
    error CannotAllowBasketToken(address token);
    error MintIsPaused();
    error TransferAmountMismatch(address asset, uint256 expected, uint256 received);
    error NothingToRedeem();
    error NothingOwed();
    error NothingToSkim();
    error RenounceDisabled();
    error NotCreator();

    constructor(address initialOwner, address feeRecipient_) Ownable(initialOwner) {
        _setFeeRecipient(feeRecipient_);
    }

    // ---------------------------------------------------------------- press

    /// @notice Press a new basket. `units[i]` is the raw amount of `assets[i]` behind one whole share.
    /// @param symbol 2 to 6 letters or digits, starting with a letter. Stored upper-case, unique.
    /// @param creatorFeeBps Fee in basis points (max 100) paid to the creator on every mint and redeem.
    function createBasket(
        string calldata name,
        string calldata symbol,
        address[] calldata assets,
        uint256[] calldata units,
        uint256 creatorFeeBps
    ) external payable nonReentrant returns (uint256 basketId, address token) {
        if (msg.value != pressFee) revert WrongPressFee(msg.value, pressFee);
        if (creatorFeeBps > MAX_CREATOR_FEE_BPS) revert FeeTooHigh(creatorFeeBps);
        uint256 nameLength = bytes(name).length;
        if (nameLength == 0 || nameLength > MAX_NAME_BYTES) revert InvalidName();
        _validateComposition(assets, units);

        string memory ticker = _normalizeSymbol(symbol);
        bytes32 key = keccak256(bytes(ticker));
        if (symbolTaken[key]) revert SymbolTaken(ticker);
        symbolTaken[key] = true;

        (basketId, token) = _store(name, ticker, creatorFeeBps);
        Basket storage b = _baskets[basketId];
        b.assets = assets;
        b.units = units;
        emit BasketComposition(basketId, assets, units);

        if (msg.value != 0) {
            (bool ok,) = feeRecipient.call{value: msg.value}("");
            if (!ok) revert PressFeeTransferFailed();
        }
    }

    function _store(string calldata name, string memory ticker, uint256 creatorFeeBps)
        private
        returns (uint256 basketId, address token)
    {
        basketId = _baskets.length;
        token = address(new BasketToken(name, ticker, basketId));
        _idPlusOne[token] = basketId + 1;
        Basket storage b = _baskets.push();
        b.token = BasketToken(token);
        b.creator = msg.sender;
        // casting to 'uint16' is safe because createBasket caps creatorFeeBps at MAX_CREATOR_FEE_BPS (100)
        // forge-lint: disable-next-line(unsafe-typecast)
        b.creatorFeeBps = uint16(creatorFeeBps);
        b.createdAt = uint64(block.timestamp);
        emit BasketCreated(basketId, token, msg.sender, name, ticker, creatorFeeBps);
    }

    // ---------------------------------------------------------------- mint / redeem

    /// @notice Deposit the stock tokens behind `shares` (rounded up) and receive shares minus fees.
    ///         The caller must have approved this vault for each asset; see {previewMint}.
    function mint(uint256 basketId, uint256 shares, address to) external nonReentrant returns (uint256 sharesOut) {
        if (mintPaused) revert MintIsPaused();
        if (shares == 0) revert ZeroShares();
        if (to == address(0)) revert ZeroAddress();
        Basket storage b = _get(basketId);

        uint256 n = b.assets.length;
        for (uint256 i; i < n; ++i) {
            address asset = b.assets[i];
            if (!isAssetAllowed[asset]) revert AssetNotAllowed(asset);
            uint256 amount = Math.mulDiv(b.units[i], shares, SHARE_UNIT, Math.Rounding.Ceil);
            uint256 before = IERC20(asset).balanceOf(address(this));
            IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
            uint256 received = IERC20(asset).balanceOf(address(this)) - before;
            if (received != amount) revert TransferAmountMismatch(asset, amount, received);
            holdings[basketId][asset] += amount;
            accounted[asset] += amount;
        }

        (uint256 creatorFee, uint256 protocolFee) = _fees(b.creatorFeeBps, shares);
        sharesOut = shares - creatorFee - protocolFee;
        BasketToken shareToken = b.token;
        if (creatorFee != 0) shareToken.mint(b.creator, creatorFee);
        if (protocolFee != 0) shareToken.mint(feeRecipient, protocolFee);
        shareToken.mint(to, sharesOut);

        emit Minted(basketId, msg.sender, to, shares, sharesOut, creatorFee, protocolFee);
    }

    /// @notice Give back `shares`. The fee part goes to the creator and protocol as shares; the rest is
    ///         burned and its stock tokens (rounded down) are sent to `to`. Never pausable.
    /// @dev If a transfer to `to` fails (for example the stock token refuses that recipient, or the
    ///      token is frozen), the amount is booked in {owed} and can be pulled later with {claim}.
    function redeem(uint256 basketId, uint256 shares, address to)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        if (shares == 0) revert ZeroShares();
        if (to == address(0)) revert ZeroAddress();
        Basket storage b = _get(basketId);

        (uint256 creatorFee, uint256 protocolFee) = _fees(b.creatorFeeBps, shares);
        uint256 burned = shares - creatorFee - protocolFee;
        BasketToken shareToken = b.token;
        if (creatorFee != 0) shareToken.vaultTransfer(msg.sender, b.creator, creatorFee);
        if (protocolFee != 0) shareToken.vaultTransfer(msg.sender, feeRecipient, protocolFee);
        shareToken.burn(msg.sender, burned);

        amounts = _payOut(basketId, b, burned, to);

        emit Redeemed(basketId, msg.sender, to, shares, burned, creatorFee, protocolFee);
    }

    function _payOut(uint256 basketId, Basket storage b, uint256 burned, address to)
        private
        returns (uint256[] memory amounts)
    {
        uint256 n = b.assets.length;
        amounts = new uint256[](n);
        bool paidSomething;
        for (uint256 i; i < n; ++i) {
            address asset = b.assets[i];
            uint256 amount = Math.mulDiv(b.units[i], burned, SHARE_UNIT);
            amounts[i] = amount;
            if (amount == 0) continue;
            paidSomething = true;
            holdings[basketId][asset] -= amount;
            if (IERC20(asset).trySafeTransfer(to, amount)) {
                accounted[asset] -= amount;
            } else {
                owed[to][asset] += amount;
                emit TransferDeferred(to, asset, amount);
            }
        }
        if (!paidSomething) revert NothingToRedeem();
    }

    /// @notice Pull stock tokens owed to you from a redemption whose transfer failed, to any address.
    function claim(address asset, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        amount = owed[msg.sender][asset];
        if (amount == 0) revert NothingOwed();
        owed[msg.sender][asset] = 0;
        accounted[asset] -= amount;
        IERC20(asset).safeTransfer(to, amount);
        emit Claimed(msg.sender, asset, to, amount);
    }

    // ---------------------------------------------------------------- creator

    /// @notice Hand the creator role of a basket, and with it all future creator fees, to another
    ///         address. Fee shares already paid stay where they are.
    /// @dev Used by {SocialLauncher} to pass a basket it pressed for a social account to the wallet
    ///      that account links. Creators can also use it to move fees to a new wallet.
    function transferCreator(uint256 basketId, address newCreator) external {
        if (newCreator == address(0)) revert ZeroAddress();
        Basket storage b = _get(basketId);
        address previous = b.creator;
        if (msg.sender != previous) revert NotCreator();
        b.creator = newCreator;
        emit CreatorTransferred(basketId, previous, newCreator);
    }

    // ---------------------------------------------------------------- views

    function basketCount() external view returns (uint256) {
        return _baskets.length;
    }

    function getBasket(uint256 basketId)
        external
        view
        returns (
            address token,
            address creator,
            uint256 creatorFeeBps,
            uint256 createdAt,
            address[] memory assets,
            uint256[] memory units
        )
    {
        Basket storage b = _get(basketId);
        return (address(b.token), b.creator, b.creatorFeeBps, b.createdAt, b.assets, b.units);
    }

    function creatorOf(uint256 basketId) external view returns (address) {
        return _get(basketId).creator;
    }

    function basketToken(uint256 basketId) external view returns (address) {
        return address(_get(basketId).token);
    }

    function basketAssets(uint256 basketId) external view returns (address[] memory assets, uint256[] memory units) {
        Basket storage b = _get(basketId);
        return (b.assets, b.units);
    }

    /// @notice Whether `symbol` is a valid ticker that no basket uses and the owner has not reserved.
    function isSymbolAvailable(string calldata symbol) external view returns (bool) {
        (bool ok, string memory ticker) = _tryNormalizeSymbol(symbol);
        return ok && !symbolTaken[keccak256(bytes(ticker))];
    }

    function isBasketToken(address token) public view returns (bool) {
        return _idPlusOne[token] != 0;
    }

    function basketIdOf(address token) external view returns (uint256) {
        uint256 idPlusOne = _idPlusOne[token];
        if (idPlusOne == 0) revert NotABasketToken(token);
        return idPlusOne - 1;
    }

    /// @notice Stock tokens needed to mint `shares`, and how the shares are split.
    function previewMint(uint256 basketId, uint256 shares)
        external
        view
        returns (uint256[] memory amountsIn, uint256 sharesOut, uint256 creatorFee, uint256 protocolFee)
    {
        Basket storage b = _get(basketId);
        uint256 n = b.assets.length;
        amountsIn = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            amountsIn[i] = Math.mulDiv(b.units[i], shares, SHARE_UNIT, Math.Rounding.Ceil);
        }
        (creatorFee, protocolFee) = _fees(b.creatorFeeBps, shares);
        sharesOut = shares - creatorFee - protocolFee;
    }

    /// @notice Stock tokens paid out for redeeming `shares`, and the fee split.
    function previewRedeem(uint256 basketId, uint256 shares)
        external
        view
        returns (uint256[] memory amountsOut, uint256 creatorFee, uint256 protocolFee)
    {
        Basket storage b = _get(basketId);
        (creatorFee, protocolFee) = _fees(b.creatorFeeBps, shares);
        uint256 burned = shares - creatorFee - protocolFee;
        uint256 n = b.assets.length;
        amountsOut = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            amountsOut[i] = Math.mulDiv(b.units[i], burned, SHARE_UNIT);
        }
    }

    // ---------------------------------------------------------------- admin

    function setAssetAllowed(address asset, bool allowed) external onlyOwner {
        if (asset == address(0)) revert ZeroAddress();
        if (isBasketToken(asset)) revert CannotAllowBasketToken(asset);
        isAssetAllowed[asset] = allowed;
        emit AssetAllowed(asset, allowed);
    }

    /// @notice Block a ticker so no basket can take it, for example the ticker of a real stock token,
    ///         so nobody can press a basket that poses as that stock.
    function reserveSymbol(string calldata symbol) external onlyOwner {
        string memory ticker = _normalizeSymbol(symbol);
        bytes32 key = keccak256(bytes(ticker));
        if (symbolTaken[key]) revert SymbolTaken(ticker);
        symbolTaken[key] = true;
        emit SymbolReserved(ticker);
    }

    function setFeeRecipient(address feeRecipient_) external onlyOwner {
        _setFeeRecipient(feeRecipient_);
    }

    function setProtocolFeeBps(uint256 bps) external onlyOwner {
        if (bps > MAX_PROTOCOL_FEE_BPS) revert FeeTooHigh(bps);
        protocolFeeBps = bps;
        emit ProtocolFeeSet(bps);
    }

    function setPressFee(uint256 fee) external onlyOwner {
        pressFee = fee;
        emit PressFeeSet(fee);
    }

    /// @notice Stops new mints only. Redeem and claim always stay open.
    function setMintPaused(bool paused) external onlyOwner {
        mintPaused = paused;
        emit MintPausedSet(paused);
    }

    /// @notice Recover tokens sent here by mistake. Can never touch what backs baskets or is owed.
    function skim(address token, address to) external onlyOwner nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        uint256 balance = IERC20(token).balanceOf(address(this));
        uint256 reserved = accounted[token];
        if (balance <= reserved) revert NothingToSkim();
        amount = balance - reserved;
        IERC20(token).safeTransfer(to, amount);
        emit Skimmed(token, to, amount);
    }

    /// @dev Renouncing would leave the allowlist and mint pause without a keeper.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------- internal

    function _get(uint256 basketId) internal view returns (Basket storage) {
        if (basketId >= _baskets.length) revert UnknownBasket(basketId);
        return _baskets[basketId];
    }

    function _fees(uint256 creatorFeeBps, uint256 shares)
        internal
        view
        returns (uint256 creatorFee, uint256 protocolFee)
    {
        creatorFee = Math.mulDiv(shares, creatorFeeBps, BPS);
        protocolFee = Math.mulDiv(shares, protocolFeeBps, BPS);
    }

    function _validateComposition(address[] calldata assets, uint256[] calldata units) internal view {
        uint256 n = assets.length;
        if (n < MIN_ASSETS || n > MAX_ASSETS) revert InvalidAssetCount(n);
        if (units.length != n) revert LengthMismatch();
        for (uint256 i; i < n; ++i) {
            address asset = assets[i];
            if (!isAssetAllowed[asset]) revert AssetNotAllowed(asset);
            if (units[i] == 0) revert ZeroUnits(asset);
            for (uint256 j; j < i; ++j) {
                if (assets[j] == asset) revert DuplicateAsset(asset);
            }
        }
    }

    function _normalizeSymbol(string calldata symbol) internal pure returns (string memory ticker) {
        bool ok;
        (ok, ticker) = _tryNormalizeSymbol(symbol);
        if (!ok) revert InvalidSymbol();
    }

    /// @dev 2 to 6 characters, A-Z and 0-9, first one a letter. Lower case is upper-cased.
    function _tryNormalizeSymbol(string calldata symbol) internal pure returns (bool ok, string memory ticker) {
        bytes calldata raw = bytes(symbol);
        uint256 len = raw.length;
        if (len < 2 || len > 6) return (false, "");
        bytes memory out = new bytes(len);
        for (uint256 i; i < len; ++i) {
            uint8 c = uint8(raw[i]);
            if (c >= 0x61 && c <= 0x7a) c -= 32;
            bool letter = c >= 0x41 && c <= 0x5a;
            bool digit = c >= 0x30 && c <= 0x39;
            if (!letter && !(digit && i != 0)) return (false, "");
            out[i] = bytes1(c);
        }
        return (true, string(out));
    }

    function _setFeeRecipient(address feeRecipient_) internal {
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        feeRecipient = feeRecipient_;
        emit FeeRecipientSet(feeRecipient_);
    }
}
