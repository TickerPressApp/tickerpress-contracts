// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {BasketVault} from "./BasketVault.sol";

/// @title SocialLauncher
/// @notice Lets the Tickerpress bots press a basket for someone who asks on X or Telegram, before that
///         person has a wallet on file. The bot pays gas and this contract pays the press fee. This
///         contract is the basket's creator in the vault and keeps its creator fee shares until the
///         account links a wallet; {claim} then sends them there and hands the creator role over, so
///         later fees go straight to that wallet.
/// @dev Roles: operators (bot hot keys) press; the attester (a separate key) signs which wallet an
///      account links, after the bot has seen that account ask for it; the owner (a multisig) manages
///      both and the ETH that pays press fees. No role can send fee shares anywhere except to the
///      wallet the account linked. A link is final: only the linked wallet can change it.
contract SocialLauncher is Ownable2Step, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    uint8 public constant PLATFORM_X = 1;
    uint8 public constant PLATFORM_TELEGRAM = 2;
    uint256 public constant MAX_HANDLE_BYTES = 32;
    bytes32 public constant LINK_TYPEHASH =
        keccak256("Link(uint8 platform,uint64 accountId,address wallet,uint256 deadline)");

    /// @notice What to press: the same fields as {BasketVault.createBasket}.
    struct Press {
        string name;
        string symbol;
        address[] assets;
        uint256[] units;
        uint256 creatorFeeBps;
    }

    /// @notice The social account a basket was pressed for. `platform` is zero for baskets pressed elsewhere.
    struct Origin {
        uint8 platform;
        uint64 accountId;
    }

    BasketVault public immutable vault;

    mapping(address => bool) public isOperator;
    address public attester;
    bool public launchPaused;
    uint256 public maxLaunchesPerAccountPerDay = 3;
    uint256 public maxLaunchesPerDay = 200;

    /// @notice basketId => the account it was pressed for.
    mapping(uint256 => Origin) public originOf;
    /// @notice account key (see {accountKey}) => linked payout wallet, zero until linked.
    mapping(bytes32 => address) public walletOf;
    /// @notice account key => day number (unix time / 1 day) => baskets pressed that day.
    mapping(bytes32 => mapping(uint256 => uint256)) public launchesOn;
    /// @notice day number => baskets pressed that day across all accounts.
    mapping(uint256 => uint256) public totalLaunchesOn;
    mapping(bytes32 => uint256[]) private _basketsOf;

    event Launched(
        uint256 indexed basketId,
        address indexed token,
        bytes32 indexed account,
        uint8 platform,
        uint64 accountId,
        string handle
    );
    event Linked(bytes32 indexed account, uint8 platform, uint64 accountId, address indexed wallet);
    event WalletChanged(bytes32 indexed account, address indexed previousWallet, address indexed newWallet);
    event FeesClaimed(uint256 indexed basketId, bytes32 indexed account, address indexed wallet, uint256 shares);
    event OperatorSet(address indexed operator, bool allowed);
    event AttesterSet(address indexed attester);
    event LaunchPausedSet(bool paused);
    event LimitsSet(uint256 perAccountPerDay, uint256 perDay);
    event EthWithdrawn(address indexed to, uint256 amount);

    error NotOperator();
    error LaunchIsPaused();
    error InvalidPlatform(uint8 platform);
    error InvalidAccount();
    error InvalidHandle();
    error AccountLimitReached();
    error DailyLimitReached();
    error InsufficientEth(uint256 balance, uint256 required);
    error ZeroAddress();
    error AlreadyLinked(address wallet);
    error NotLinked();
    error NotWallet();
    error SignatureExpired();
    error BadSignature();
    error NotLaunchedHere(uint256 basketId);
    error EthTransferFailed();
    error RenounceDisabled();

    constructor(BasketVault vault_, address initialOwner, address attester_)
        Ownable(initialOwner)
        EIP712("Tickerpress SocialLauncher", "1")
    {
        if (address(vault_) == address(0)) revert ZeroAddress();
        vault = vault_;
        _setAttester(attester_);
    }

    /// @notice Press fees are paid from this balance.
    receive() external payable {}

    // ---------------------------------------------------------------- operator

    /// @notice Press a basket for a social account. Only operators (the bots) can call this.
    /// @param handle Display name such as "@alice", for apps only. The account id is what counts.
    function launchFor(uint8 platform, uint64 accountId, string calldata handle, Press calldata p)
        external
        nonReentrant
        returns (uint256 basketId, address token)
    {
        if (!isOperator[msg.sender]) revert NotOperator();
        if (launchPaused) revert LaunchIsPaused();
        if (bytes(handle).length > MAX_HANDLE_BYTES) revert InvalidHandle();
        bytes32 account = accountKey(platform, accountId);
        _countLaunch(account);
        (basketId, token) = _press(p);

        originOf[basketId] = Origin(platform, accountId);
        _basketsOf[account].push(basketId);
        emit Launched(basketId, token, account, platform, accountId, handle);

        // Already linked: the wallet is the creator from the start.
        address wallet = walletOf[account];
        if (wallet != address(0)) vault.transferCreator(basketId, wallet);
    }

    // ---------------------------------------------------------------- link and claim

    /// @notice Link a social account to the wallet that receives its creator fees. Anyone can send
    ///         this; it needs the attester's signature over {hashLink}. A link cannot be replaced.
    function link(uint8 platform, uint64 accountId, address wallet, uint256 deadline, bytes calldata signature) public {
        if (wallet == address(0)) revert ZeroAddress();
        // Deadlines are minutes away; validator drift of seconds does not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert SignatureExpired();
        bytes32 account = accountKey(platform, accountId);
        address current = walletOf[account];
        if (current != address(0)) revert AlreadyLinked(current);
        bytes32 digest = hashLink(platform, accountId, wallet, deadline);
        if (!SignatureChecker.isValidSignatureNow(attester, digest, signature)) revert BadSignature();
        walletOf[account] = wallet;
        emit Linked(account, platform, accountId, wallet);
    }

    /// @notice {link}, then {claim} every basket pressed for the account. For an account with hundreds of
    ///         baskets this can exceed the block gas limit: call {link}, then {claim} in batches.
    function linkAndClaim(uint8 platform, uint64 accountId, address wallet, uint256 deadline, bytes calldata signature)
        external
        nonReentrant
        returns (uint256 baskets)
    {
        link(platform, accountId, wallet, deadline, signature);
        uint256[] storage ids = _basketsOf[accountKey(platform, accountId)];
        baskets = ids.length;
        for (uint256 i; i < baskets; ++i) {
            _claim(ids[i]);
        }
    }

    /// @notice Send the fee shares held for each basket to its account's linked wallet and make that
    ///         wallet the basket's creator. Anyone can call this; shares only go to the linked wallet.
    function claim(uint256[] calldata basketIds) external nonReentrant {
        for (uint256 i; i < basketIds.length; ++i) {
            _claim(basketIds[i]);
        }
    }

    /// @notice The linked wallet can point the account at a new wallet. Baskets already claimed keep
    ///         the old wallet as creator; it can move them with {BasketVault.transferCreator}.
    function setWallet(uint8 platform, uint64 accountId, address newWallet) external {
        if (newWallet == address(0)) revert ZeroAddress();
        bytes32 account = accountKey(platform, accountId);
        address current = walletOf[account];
        if (current == address(0)) revert NotLinked();
        if (msg.sender != current) revert NotWallet();
        walletOf[account] = newWallet;
        emit WalletChanged(account, current, newWallet);
    }

    // ---------------------------------------------------------------- views

    /// @notice The key an account is stored under. Reverts for an unknown platform or a zero id.
    function accountKey(uint8 platform, uint64 accountId) public pure returns (bytes32) {
        if (platform != PLATFORM_X && platform != PLATFORM_TELEGRAM) revert InvalidPlatform(platform);
        if (accountId == 0) revert InvalidAccount();
        return keccak256(abi.encode(platform, accountId));
    }

    /// @notice EIP-712 digest the attester signs to link `wallet` to an account.
    function hashLink(uint8 platform, uint64 accountId, address wallet, uint256 deadline)
        public
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(keccak256(abi.encode(LINK_TYPEHASH, platform, accountId, wallet, deadline)));
    }

    /// @notice Every basket pressed for an account, oldest first.
    function basketsOf(uint8 platform, uint64 accountId) external view returns (uint256[] memory) {
        return _basketsOf[accountKey(platform, accountId)];
    }

    /// @notice Fee shares of `basketId` waiting here for its account to link a wallet.
    function pendingFees(uint256 basketId) external view returns (uint256) {
        if (originOf[basketId].platform == 0) return 0;
        return IERC20(vault.basketToken(basketId)).balanceOf(address(this));
    }

    // ---------------------------------------------------------------- admin

    function setOperator(address operator, bool allowed) external onlyOwner {
        if (operator == address(0)) revert ZeroAddress();
        isOperator[operator] = allowed;
        emit OperatorSet(operator, allowed);
    }

    function setAttester(address attester_) external onlyOwner {
        _setAttester(attester_);
    }

    function setLaunchPaused(bool paused) external onlyOwner {
        launchPaused = paused;
        emit LaunchPausedSet(paused);
    }

    function setLimits(uint256 perAccountPerDay, uint256 perDay) external onlyOwner {
        maxLaunchesPerAccountPerDay = perAccountPerDay;
        maxLaunchesPerDay = perDay;
        emit LimitsSet(perAccountPerDay, perDay);
    }

    /// @notice Take back ETH set aside for press fees. Fee shares can never be taken this way.
    function withdrawEth(address payable to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
        emit EthWithdrawn(to, amount);
    }

    /// @dev Renouncing would leave the operators and attester without a keeper.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------- internal

    function _countLaunch(bytes32 account) private {
        // Day numbers only bucket a daily cap; validator drift of seconds does not matter.
        // forge-lint: disable-next-line(block-timestamp)
        uint256 day = block.timestamp / 1 days;
        if (++launchesOn[account][day] > maxLaunchesPerAccountPerDay) revert AccountLimitReached();
        if (++totalLaunchesOn[day] > maxLaunchesPerDay) revert DailyLimitReached();
    }

    function _press(Press calldata p) private returns (uint256 basketId, address token) {
        uint256 fee = vault.pressFee();
        if (address(this).balance < fee) revert InsufficientEth(address(this).balance, fee);
        return vault.createBasket{value: fee}(p.name, p.symbol, p.assets, p.units, p.creatorFeeBps);
    }

    function _claim(uint256 basketId) internal {
        Origin memory o = originOf[basketId];
        if (o.platform == 0) revert NotLaunchedHere(basketId);
        bytes32 account = accountKey(o.platform, o.accountId);
        address wallet = walletOf[account];
        if (wallet == address(0)) revert NotLinked();

        // Hand over the role first so no later fee lands here.
        if (vault.creatorOf(basketId) == address(this)) vault.transferCreator(basketId, wallet);
        IERC20 token = IERC20(vault.basketToken(basketId));
        uint256 shares = token.balanceOf(address(this));
        if (shares != 0) token.safeTransfer(wallet, shares);
        emit FeesClaimed(basketId, account, wallet, shares);
    }

    function _setAttester(address attester_) internal {
        if (attester_ == address(0)) revert ZeroAddress();
        attester = attester_;
        emit AttesterSet(attester_);
    }
}
