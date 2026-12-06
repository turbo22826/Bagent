
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IV2Factory, IV2Pair, IV2Router} from "./interfaces/External.sol";

interface IBagentV2Pair is IV2Pair {
    function sync() external;
}

/// @notice Capped, on-demand issuance by the bound Mint contract. No premint.
contract BagentToken is ERC20, Ownable2Step, ReentrancyGuard {
    uint256 public constant MAX_SUPPLY = 4_444_444_000_000 ether;
    uint256 public constant MAX_MINT_SHARES = 4_444_444;
    uint256 private constant BPS = 10_000;
    uint256 public constant CHARITY_FEE_BPS = 20;
    uint256 public constant BURN_FEE_BPS = 130;
    uint256 public constant SWAP_FEE_BPS = 50;
    /// @notice Combined charity and community BAGENT fees required for one swap.
    uint256 public constant CHARITY_THRESHOLD = 2_000_0000 ether;
    uint256 public constant CHARITY_MIN_OUT_BPS = 9500;
    uint256 public constant LP_BURN_DENOMINATOR = 1_000_000;
    uint256 public constant LP_BURN_DURATION = 30 days;
    address public constant DEAD = address(0xdead);
    address public constant feeRecipient = 0x2f116839eBE80728eB097dd5bDf5210f14492E86;
    address public immutable quoteToken;
    address public immutable charity;
    IV2Router public immutable router;
    FeeSwapReceiver public immutable feeSwapReceiver;
    address public minter;
    address public pair;
    bool public tradingOpen;
    uint256 public totalIssued;
    bool public mintingClosed;
    uint256 public pendingSwapTokens;
    uint256 public lastLpBurnAt;
    uint256 public lpBurnEndsAt = type(uint256).max;
    bool private bagentIsToken0;
    mapping(address => bool) public whitelist;
    uint256 public pendingCharityTokens;

    event SystemBound(address indexed minter, address indexed pair);
    event WhitelistUpdated(address indexed account, bool allowed);
    event FeeRecipientConfigured(address indexed recipient);
    event TradingOpened(uint256 openedAt);
    event TaxCollected(uint256 charityTokens, uint256 burnedTokens);
    event SwapFeesProcessed(address indexed recipient, uint256 bagentIn, uint256 bncbOut);
    event SwapFeesDeferred(uint256 pendingTokens);
    event CharityProcessed(uint256 bagentIn, uint256 bncbOut);
    event LpBurned(uint256 amount, uint256 pairBalanceAfter, uint256 circulatingAfter);
    event MintingClosed(uint256 totalIssued, uint256 burnedRemainder);
    error InvalidConfig();
    error TradingClosed();
    error UnauthorizedMinter();
    error CapExceeded();
    error MintingDisabled();
    error OnlySelf();

    constructor(address admin, address quote_, address charity_, address router_)
        ERC20("BOND AGENT", "BAGENT")
        Ownable(admin)
    {
        if (
            quote_.code.length == 0 || router_.code.length == 0 || charity_ == address(0) || charity_ == DEAD
                || charity_ == address(this) || feeRecipient == address(this)
        ) revert InvalidConfig();
        quoteToken = quote_;
        charity = charity_;
        router = IV2Router(router_);
        FeeSwapReceiver receiver = new FeeSwapReceiver(IERC20(quote_));
        if (charity_ == address(receiver) || feeRecipient == address(receiver)) revert InvalidConfig();
        feeSwapReceiver = receiver;
        emit FeeRecipientConfigured(feeRecipient);
    }

    function bindSystem(address minter_, address pair_) external onlyOwner {
        if (
            minter != address(0) || minter_.code.length == 0 || pair_.code.length == 0 || pair_ == minter_
                || pair_ == charity || pair_ == feeRecipient
                || IV2Factory(router.factory()).getPair(address(this), quoteToken) != pair_
        ) revert InvalidConfig();
        address token0 = IV2Pair(pair_).token0();
        address token1 = IV2Pair(pair_).token1();
        bagentIsToken0 = token0 == address(this);
        if (bagentIsToken0 ? token1 != quoteToken : (token0 != quoteToken || token1 != address(this))) {
            revert InvalidConfig();
        }
        minter = minter_;
        pair = pair_;
        _setWhitelist(minter_, true);
        emit SystemBound(minter_, pair_);
    }

    function setWhitelist(address account, bool allowed) external onlyOwner {
        _setWhitelist(account, allowed);
    }

    function _setWhitelist(address account, bool allowed) private {
        if (account == address(0)) revert InvalidConfig();
        whitelist[account] = allowed;
        emit WhitelistUpdated(account, allowed);
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != minter) revert UnauthorizedMinter();
        if (mintingClosed) revert MintingDisabled();
        if (to == address(0) || amount == 0) revert InvalidConfig();
        if (amount > MAX_SUPPLY - totalIssued) revert CapExceeded();
        totalIssued += amount;
        _mint(to, amount);
    }

    function remainingMintable() external view returns (uint256) {
        return mintingClosed ? 0 : MAX_SUPPLY - totalIssued;
    }

    /// @notice Finalize issuance when the bound Mint contract requests it.
    function closeMinting() external {
        if (msg.sender != minter) revert UnauthorizedMinter();
        if (mintingClosed) revert MintingDisabled();
        mintingClosed = true;
        lpBurnEndsAt = block.timestamp + LP_BURN_DURATION;
        uint256 remainder = MAX_SUPPLY - totalIssued;
        if (remainder != 0) {
            totalIssued = MAX_SUPPLY;
            _mint(DEAD, remainder);
        }
        emit MintingClosed(totalIssued, remainder);
    }

    function openTrading() external {
        if (
            (msg.sender != minter && msg.sender != owner()) || tradingOpen || pair == address(0)
        ) revert InvalidConfig();
        (uint112 reserve0, uint112 reserve1,) = IV2Pair(pair).getReserves();
        if (reserve0 == 0 || reserve1 == 0) revert InvalidConfig();
        tradingOpen = true;
        lastLpBurnAt = block.timestamp;
        emit TradingOpened(block.timestamp);
    }

    function circulatingSupply() public view returns (uint256) {
        return totalSupply() - balanceOf(DEAD);
    }

    /// @notice The interval is zero when the pool holds at most 5% of circulating BAGENT.
    /// @return interval Minimum time between burns, in seconds.
    /// @return burnPpm Fraction of the pool's BAGENT balance to burn, in parts per million.
    function lpBurnRule() public view returns (uint256 interval, uint256 burnPpm) {
        uint256 scaledPoolBalance = balanceOf(pair) * 100;
        uint256 circulating = circulatingSupply();
        if (scaledPoolBalance <= circulating * 5) return (0, 0);
        if (scaledPoolBalance < circulating * 10) return (3 minutes, 100);
        if (scaledPoolBalance < circulating * 15) return (1 minutes, 100);
        if (scaledPoolBalance < circulating * 20) return (30 seconds, 100);
        if (scaledPoolBalance < circulating * 25) return (10 seconds, 100);
        if (scaledPoolBalance < circulating * 30) return (10 seconds, 120);
        if (scaledPoolBalance < circulating * 35) return (10 seconds, 150);
        if (scaledPoolBalance < circulating * 40) return (10 seconds, 180);
        if (scaledPoolBalance < circulating * 45) return (10 seconds, 200);
        if (scaledPoolBalance < circulating * 50) return (10 seconds, 300);
        if (scaledPoolBalance < circulating * 55) return (10 seconds, 400);
        if (scaledPoolBalance < circulating * 60) return (10 seconds, 500);
        return (10 seconds, 1_000);
    }

    /// @notice Any caller can execute one due burn. Missed intervals do not accumulate.
    function burnLp() public returns (uint256) {
        if (!tradingOpen || block.timestamp >= lpBurnEndsAt || _reentrancyGuardEntered()) return 0;
        (uint256 interval, uint256 burnPpm) = lpBurnRule();
        if (interval == 0 || block.timestamp < lastLpBurnAt + interval) return 0;
        uint256 amount = balanceOf(pair) * burnPpm / LP_BURN_DENOMINATOR;
        if (amount == 0) return 0;
        // A locked pair reverts sync; the self-call also rolls back the transfer and timestamp.
        try this.executeLpBurn(amount) returns (bool burned) {
            return burned ? amount : 0;
        } catch {
            return 0;
        }
    }

    function executeLpBurn(uint256 amount) external nonReentrant returns (bool) {
        if (msg.sender != address(this)) revert OnlySelf();
        if (!_pairSettled()) return false;
        lastLpBurnAt = block.timestamp;
        super._update(pair, DEAD, amount);
        IBagentV2Pair(pair).sync();
        emit LpBurned(amount, balanceOf(pair), circulatingSupply());
        return true;
    }

    /// @notice Swap accumulated BAGENT fees once the V2 pair can accept a new swap.
    function processSwapFees() public returns (uint256) {
        uint256 amount = pendingCharityTokens + pendingSwapTokens;
        if (!tradingOpen || amount < CHARITY_THRESHOLD || _reentrancyGuardEntered()) return 0;
        try this.executeSwapFees(amount) returns (uint256 received) {
            return received;
        } catch {
            emit SwapFeesDeferred(amount);
            return 0;
        }
    }

    function executeSwapFees(uint256 amount) external nonReentrant returns (uint256 received) {
        if (msg.sender != address(this)) revert OnlySelf();
        if (!_pairSettled()) return 0;
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = quoteToken;
        uint256[] memory quoted = router.getAmountsOut(amount, path);
        if (quoted.length != 2 || quoted[1] == 0) return 0;
        uint256 minOut = Math.max(1, Math.mulDiv(quoted[1], CHARITY_MIN_OUT_BPS, BPS));
        IERC20 quote = IERC20(quoteToken);
        address receiver = address(feeSwapReceiver);
        uint256 before_ = quote.balanceOf(receiver);
        uint256 charityTokens = pendingCharityTokens;
        uint256 communityTokens = pendingSwapTokens;
        pendingCharityTokens = 0;
        pendingSwapTokens = 0;
        _approve(address(this), address(router), amount);
        router.swapExactTokensForTokensSupportingFeeOnTransferTokens(amount, minOut, path, receiver, block.timestamp);
        _approve(address(this), address(router), 0);
        uint256 proceeds = quote.balanceOf(receiver) - before_;
        uint256 charityOut = Math.mulDiv(proceeds, charityTokens, amount);
        uint256 charityReceived = _sendSwapProceeds(charity, charityTokens, charityOut);
        if (charityTokens != 0) emit CharityProcessed(charityTokens, charityReceived);
        received = charityReceived + _sendSwapProceeds(feeRecipient, communityTokens, proceeds - charityOut);
    }

    function _sendSwapProceeds(address recipient, uint256 bagentIn, uint256 amount)
        private
        returns (uint256 received)
    {
        if (bagentIn == 0) return 0;
        if (amount != 0) received = feeSwapReceiver.forward(recipient, amount);
        emit SwapFeesProcessed(recipient, bagentIn, received);
    }

    /// @dev Never sync or start another swap when either asset has an unsettled V2 input.
    function _pairSettled() private view returns (bool) {
        (uint112 reserve0, uint112 reserve1,) = IV2Pair(pair).getReserves();
        (uint112 bagentReserve, uint112 quoteReserve) = bagentIsToken0 ? (reserve0, reserve1) : (reserve1, reserve0);
        return bagentReserve != 0 && quoteReserve != 0 && balanceOf(pair) == bagentReserve
            && IERC20(quoteToken).balanceOf(pair) == quoteReserve;
    }

    function _update(address from, address to, uint256 value) internal override {
        bool whitelisted = whitelist[from] || whitelist[to];
        if (!tradingOpen && from != address(0) && to != address(0) && !whitelisted) revert TradingClosed();
        if (value != 0 && from != address(0) && to != address(0) && from != pair && from != address(this)) burnLp();
        if (
            value == 0 || whitelisted || from == address(0) || to == address(0) || from == minter || to == minter
                || from == address(this) || (from != pair && to != pair)
        ) {
            super._update(from, to, value);
            return;
        }

        uint256 balance = balanceOf(from);
        if (balance < value) revert ERC20InsufficientBalance(from, balance, value);
        uint256 charityTokens = value * CHARITY_FEE_BPS / BPS;
        uint256 swapTokens = value * SWAP_FEE_BPS / BPS;
        uint256 tax = value * (CHARITY_FEE_BPS + BURN_FEE_BPS + SWAP_FEE_BPS) / BPS;
        uint256 burned = tax - charityTokens - swapTokens;
        uint256 feesToSwap = charityTokens + swapTokens;
        if (burned != 0) super._update(from, DEAD, burned);
        if (feesToSwap != 0) {
            super._update(from, address(this), feesToSwap);
            pendingCharityTokens += charityTokens;
            pendingSwapTokens += swapTokens;
        }
        if (to == pair && from != pair) processSwapFees();
        super._update(from, to, value - tax);
        emit TaxCollected(charityTokens, burned);
    }
}

/// @notice Receives BNCB from swaps and forwards it at the BAGENT token's instruction.
contract FeeSwapReceiver {
    using SafeERC20 for IERC20;

    IERC20 private immutable quoteToken;
    address private immutable token;

    error OnlyToken();

    constructor(IERC20 quoteToken_) {
        quoteToken = quoteToken_;
        token = msg.sender;
    }

    function forward(address recipient, uint256 amount) external returns (uint256 received) {
        if (msg.sender != token) revert OnlyToken();
        uint256 before_ = quoteToken.balanceOf(recipient);
        quoteToken.safeTransfer(recipient, amount);
        return quoteToken.balanceOf(recipient) - before_;
    }
}
