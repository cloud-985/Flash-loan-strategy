// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@uniswap/v2-periphery/contracts/interfaces/IUniswapV2Router02.sol";
import "@uniswap/v2-core/contracts/interfaces/IUniswapV2Pair.sol";
import "@uniswap/v2-core/contracts/interfaces/IUniswapV2Factory.sol";
import {FlashLoanSimpleReceiverBase} from "@aave/core-v3/contracts/flashloan/base/FlashLoanSimpleReceiverBase.sol";
import {IPoolAddressesProvider} from "@aave/core-v3/contracts/interfaces/IPoolAddressesProvider.sol";
import {IERC20 as AaveIERC20} from "@aave/core-v3/contracts/dependencies/openzeppelin/contracts/IERC20.sol";

contract FlashLoanArbitrage is FlashLoanSimpleReceiverBase {
    address public owner;
    IUniswapV2Router02 public uniswapRouter;
    IUniswapV2Router02 public sushiswapRouter;
    IUniswapV2Factory public uniswapFactory;
    IUniswapV2Factory public sushiswapFactory;

    uint256 constant DEX_FEE_BIPS = 30; // 0.3% per swap (in basis points)
    uint256 constant GAS_ESTIMATE = 500000; // Conservative gas estimate for the entire transaction

    event ProfitCalculationFailed(
        uint256 amount,
        uint256 priceDiff,
        uint256 premium,
        uint256 dexFees,
        uint256 gasFee,
        int256 netProfit
    );

    event ArbitrageAttempt(
        address token0,
        address token1,
        uint256 amount,
        uint256 uniPrice,
        uint256 sushiPrice
    );

    constructor(
        address _provider,
        address _uniswapRouter,
        address _sushiswapRouter,
        address _uniswapFactory,
        address _sushiswapFactory
    ) FlashLoanSimpleReceiverBase(IPoolAddressesProvider(_provider)) {
        owner = msg.sender;
        uniswapRouter = IUniswapV2Router02(_uniswapRouter);
        sushiswapRouter = IUniswapV2Router02(_sushiswapRouter);
        uniswapFactory = IUniswapV2Factory(_uniswapFactory);
        sushiswapFactory = IUniswapV2Factory(_sushiswapFactory);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only contract owner");
        _;
    }

    function initiateArbitrage(address token0, address token1, uint256 amount) external onlyOwner {
        require(token0 != address(0) && token1 != address(0), "Invalid token addresses");
        require(amount > 0, "Invalid amount");

        // Encode token1 into params for use in executeOperation
        bytes memory params = abi.encode(token1);
        POOL.flashLoanSimple(address(this), token0, amount, params, 0);
    }

    struct PriceData {
        uint256 uniPrice;
        uint256 sushiPrice;
        uint256 priceDiff;
    }

    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata params
    ) external override returns (bool) {
        require(msg.sender == address(POOL), "Invalid caller");
        require(initiator == address(this), "Unauthorized initiator");

        // Decode token1 from params
        address token1 = abi.decode(params, (address));
        require(token1 != address(0), "Invalid token1 from params");

        PriceData memory priceData = _getPriceData(asset, token1);

        emit ArbitrageAttempt(asset, token1, amount, priceData.uniPrice, priceData.sushiPrice);

        // Pass tx.gasprice to _isProfitable
        if (_isProfitable(amount, priceData.priceDiff, premium, tx.gasprice)) {
            _executeTrades(asset, token1, amount, priceData.uniPrice, priceData.sushiPrice);
            _repayAndExtractProfit(asset, amount, premium);
        } else {
            // Emit event here instead of in _isProfitable
            uint256 dexFees = (amount * DEX_FEE_BIPS * 2) / 10000;
            uint256 gasFee = tx.gasprice * GAS_ESTIMATE;
            int256 netProfit = int256((priceData.priceDiff * amount) / 1e18) - int256(premium) - int256(dexFees) - int256(gasFee);
            emit ProfitCalculationFailed(amount, priceData.priceDiff, premium, dexFees, gasFee, netProfit);

            // Approve full amount (Aave will revert if balance < amount + premium)
            uint256 repayAmount = amount + premium;
            AaveIERC20(asset).approve(address(POOL), repayAmount);
        }

        return true;
    }

    function _getPriceData(address token0, address token1) internal view returns (PriceData memory) {
        (uint256 uniReserve0, uint256 uniReserve1,) = getReserves(uniswapFactory, token0, token1);
        (uint256 sushiReserve0, uint256 sushiReserve1,) = getReserves(sushiswapFactory, token0, token1);

        require(uniReserve0 > 0 && sushiReserve0 > 0, "Liquidity pool does not exist or has no reserves");

        uint256 uniPrice = uniReserve1 * 1e18 / uniReserve0;
        uint256 sushiPrice = sushiReserve1 * 1e18 / sushiReserve0;
        uint256 priceDiff = uniPrice > sushiPrice ? uniPrice - sushiPrice : sushiPrice - uniPrice;

        return PriceData({
            uniPrice: uniPrice,
            sushiPrice: sushiPrice,
            priceDiff: priceDiff
        });
    }

    function _isProfitable(uint256 amount, uint256 priceDiff, uint256 premium, uint256 gasPrice) internal pure returns (bool) {
            // Calculate gross profit from price diff
            uint256 grossProfit = (priceDiff * amount) / 1e18;

            // DEX fees: two swaps, each 0.3%
            uint256 dexFees = (amount * DEX_FEE_BIPS * 2) / 10000;

            // Gas fee estimate
            uint256 gasFee = gasPrice * GAS_ESTIMATE;

            // Net profit
            int256 netProfit = int256(grossProfit) - int256(premium) - int256(dexFees) - int256(gasFee);

            // Move emit to caller to keep function pure
            // Emit ProfitCalculationFailed in executeOperation if needed
            return netProfit > 0;
    }

    function _executeTrades(address token0, address token1, uint256 amount, uint256 uniPrice, uint256 sushiPrice) internal {
        // Calculate minAmountOut to protect against slippage (e.g., 99% of expected)
        uint256 expectedOut;

        if (uniPrice > sushiPrice) {
            // Buy low on Sushi, sell high on Uni
            // Expected out on Sushi: amount * sushiPrice / 1e18 * (1 - 0.3%)
            expectedOut = (amount * sushiPrice / 1e18) * (10000 - DEX_FEE_BIPS) / 10000;
            uint256 minOutSushi = expectedOut * 99 / 100; // 1% slippage tolerance

            AaveIERC20(token0).approve(address(sushiswapRouter), amount);
            address[] memory path = new address[](2);
            path[0] = token0;
            path[1] = token1;
            sushiswapRouter.swapExactTokensForTokens(amount, minOutSushi, path, address(this), block.timestamp + 300);

            uint256 token1Amount = AaveIERC20(token1).balanceOf(address(this));

            // Expected out on Uni: token1Amount * (1e18 / uniPrice) * (1 - 0.3%)
            expectedOut = (token1Amount * 1e18 / uniPrice) * (10000 - DEX_FEE_BIPS) / 10000;
            uint256 minOutUni = expectedOut * 99 / 100;

            AaveIERC20(token1).approve(address(uniswapRouter), token1Amount);
            path[0] = token1;
            path[1] = token0;
            uniswapRouter.swapExactTokensForTokens(token1Amount, minOutUni, path, address(this), block.timestamp + 300);
        } else {
            // Buy low on Uni, sell high on Sushi
            expectedOut = (amount * uniPrice / 1e18) * (10000 - DEX_FEE_BIPS) / 10000;
            uint256 minOutUni = expectedOut * 99 / 100;

            AaveIERC20(token0).approve(address(uniswapRouter), amount);
            address[] memory path = new address[](2);
            path[0] = token0;
            path[1] = token1;
            uniswapRouter.swapExactTokensForTokens(amount, minOutUni, path, address(this), block.timestamp + 300);

            uint256 token1Amount = AaveIERC20(token1).balanceOf(address(this));

            expectedOut = (token1Amount * 1e18 / sushiPrice) * (10000 - DEX_FEE_BIPS) / 10000;
            uint256 minOutSushi = expectedOut * 99 / 100;

            AaveIERC20(token1).approve(address(sushiswapRouter), token1Amount);
            path[0] = token1;
            path[1] = token0;
            sushiswapRouter.swapExactTokensForTokens(token1Amount, minOutSushi, path, address(this), block.timestamp + 300);
        }
    }

    function _repayAndExtractProfit(address asset, uint256 loanAmount, uint256 premium) internal {
        uint256 repayAmount = loanAmount + premium;
        AaveIERC20(asset).approve(address(POOL), repayAmount);

        uint256 balance = AaveIERC20(asset).balanceOf(address(this));
        require(balance >= repayAmount, "Insufficient balance to repay loan");

        // No manual transfer; Aave pool will pull the approved amount
        // Extract profit if any
        if (balance > repayAmount) {
            uint256 profit = balance - repayAmount;
            AaveIERC20(asset).transfer(owner, profit);
        }
    }

    function getReserves(IUniswapV2Factory factory, address tokenA, address tokenB) internal view returns (uint reserveA, uint reserveB, uint32 blockTimestampLast) {
        address pair = factory.getPair(tokenA, tokenB);
        if (pair == address(0)) {
            return (0, 0, 0);
        }
        IUniswapV2Pair pairContract = IUniswapV2Pair(pair);
        (reserveA, reserveB, blockTimestampLast) = pairContract.getReserves();
        if (tokenA > tokenB) {
            (reserveA, reserveB) = (reserveB, reserveA);
        }
    }

    function withdraw(address token) external onlyOwner {
        IERC20(token).transfer(owner, IERC20(token).balanceOf(address(this)));
    }
}