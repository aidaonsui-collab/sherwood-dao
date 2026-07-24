// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Authority} from "./Authority.sol";
import {Heist} from "./Heist.sol";

/// @notice Minimal WETH surface (deposit + ERC20).
interface IWETH is IERC20 {
    function deposit() external payable;
}

/// @notice Uniswap V2 Router02-style ETH → tokens swap.
interface IUniswapV2Router02 {
    function WETH() external view returns (address);

    function swapExactETHForTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external payable returns (uint256[] memory amounts);

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}

/**
 * @title EthHeistRouter
 * @notice Lets buyers bond WOOD by sending native ETH (or WETH).
 *         Flow: ETH → (wrap) → WETH → swap to market quote (USDG) → Heist.depositFor(buyer).
 *
 *         Governor sets the V2-style `router` when a WETH/USDG market exists on-chain.
 *         Quote token is read from Heist.market (must already be the Treasury RFV asset).
 *
 *         Does not custody funds beyond the tx: leftover dust WETH/USDG is refunded to the buyer.
 */
contract EthHeistRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    Authority public immutable authority;
    Heist public immutable heist;
    IWETH public immutable weth;
    /// @notice Expected Heist quote (USDG). Checked against Heist.market.quote on each bond.
    IERC20 public immutable quote;

    IUniswapV2Router02 public router;

    event RouterSet(address indexed router);
    event BondedWithEth(
        address indexed buyer, uint256 ethIn, uint256 quoteOut, uint256 woodPayout
    );
    event BondedWithWeth(
        address indexed buyer, uint256 wethIn, uint256 quoteOut, uint256 woodPayout
    );

    error ZeroAddress();
    error ZeroAmount();
    error NotConfigured();
    error BadPath();
    error QuoteMismatch(address expected, address market);
    error MarketDisabled();

    constructor(address authority_, address heist_, address weth_, address quote_) {
        if (
            authority_ == address(0) || heist_ == address(0) || weth_ == address(0)
                || quote_ == address(0)
        ) {
            revert ZeroAddress();
        }
        authority = Authority(authority_);
        heist = Heist(heist_);
        weth = IWETH(weth_);
        quote = IERC20(quote_);
    }

    modifier onlyGovernor() {
        if (!authority.hasRole(authority.GOVERNOR(), msg.sender)) {
            revert Authority.NotAuthorized(authority.GOVERNOR(), msg.sender);
        }
        _;
    }

    receive() external payable {
        // Accept ETH only during swapExactETHForTokens / intentional sends in bondWithEth.
    }

    function setRouter(address router_) external onlyGovernor {
        if (router_ == address(0)) revert ZeroAddress();
        router = IUniswapV2Router02(router_);
        emit RouterSet(router_);
    }

    /// @notice Bond by sending native ETH. Swaps ETH → quote (USDG) then opens a Heist bond for caller.
    /// @param minQuoteOut Min USDG (raw token units) from the swap (slippage).
    /// @param deadline Swap deadline (unix seconds).
    function bondWithEth(uint256 minQuoteOut, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 payout, uint256 quoteOut)
    {
        if (msg.value == 0) revert ZeroAmount();
        quoteOut = _swapEthForQuote(msg.value, minQuoteOut, deadline);
        payout = _bondQuoteFor(msg.sender, quoteOut);
        emit BondedWithEth(msg.sender, msg.value, quoteOut, payout);
    }

    /// @notice Bond with WETH already held. Pulls WETH from caller, swaps → quote, bonds for caller.
    function bondWithWeth(uint256 wethAmount, uint256 minQuoteOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 payout, uint256 quoteOut)
    {
        if (wethAmount == 0) revert ZeroAmount();
        IERC20(address(weth)).safeTransferFrom(msg.sender, address(this), wethAmount);
        quoteOut = _swapWethForQuote(wethAmount, minQuoteOut, deadline);
        payout = _bondQuoteFor(msg.sender, quoteOut);
        emit BondedWithWeth(msg.sender, wethAmount, quoteOut, payout);
    }

    // ── internal ─────────────────────────────────────────────────────────────

    function _requireRouterAndMarket() internal view returns (address marketQuote) {
        if (address(router) == address(0)) revert NotConfigured();
        bool enabled;
        (marketQuote,,,,,,, enabled) = _market();
        if (!enabled) revert MarketDisabled();
        if (marketQuote != address(quote)) revert QuoteMismatch(address(quote), marketQuote);
    }

    /// @dev Heist.market() returns the Market struct fields in declaration order.
    function _market()
        internal
        view
        returns (
            address q,
            address oracle,
            uint8 quoteDecimals,
            uint256 capacity,
            uint256 totalDebt,
            uint256 controlVariable,
            uint256 vestingTerm,
            bool enabled
        )
    {
        return heist.market();
    }

    function _swapEthForQuote(uint256 ethIn, uint256 minQuoteOut, uint256 deadline)
        internal
        returns (uint256 quoteOut)
    {
        _requireRouterAndMarket();
        address[] memory path = new address[](2);
        path[0] = address(weth);
        path[1] = address(quote);

        uint256 before = quote.balanceOf(address(this));
        router.swapExactETHForTokens{value: ethIn}(minQuoteOut, path, address(this), deadline);
        quoteOut = quote.balanceOf(address(this)) - before;
        if (quoteOut < minQuoteOut) revert BadPath();
    }

    function _swapWethForQuote(uint256 wethIn, uint256 minQuoteOut, uint256 deadline)
        internal
        returns (uint256 quoteOut)
    {
        _requireRouterAndMarket();
        address[] memory path = new address[](2);
        path[0] = address(weth);
        path[1] = address(quote);

        IERC20(address(weth)).forceApprove(address(router), wethIn);
        uint256 before = quote.balanceOf(address(this));
        router.swapExactTokensForTokens(wethIn, minQuoteOut, path, address(this), deadline);
        IERC20(address(weth)).forceApprove(address(router), 0);
        quoteOut = quote.balanceOf(address(this)) - before;
        if (quoteOut < minQuoteOut) revert BadPath();
    }

    function _bondQuoteFor(address beneficiary, uint256 quoteAmount) internal returns (uint256 payout) {
        if (quoteAmount == 0) revert ZeroAmount();
        quote.forceApprove(address(heist), quoteAmount);
        payout = heist.depositFor(beneficiary, quoteAmount);
        quote.forceApprove(address(heist), 0);
        // Refund any dust (should be zero in normal path).
        uint256 dust = quote.balanceOf(address(this));
        if (dust > 0) quote.safeTransfer(beneficiary, dust);
    }
}
