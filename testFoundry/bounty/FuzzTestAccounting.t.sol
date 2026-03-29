// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.20;

import "testFoundry/utils/testStarter.sol";
import "contracts/helpers/BaseConnector.sol";
import "contracts/accountingManager/NoyaFeeReceiver.sol";
import "testFoundry/utils/resources/OptimismAddresses.sol";
import "testFoundry/utils/mocks/ConnectorMock2.sol";

/**
 * @title FuzzTestAccounting
 * @notice Advanced Fuzz Tests สำหรับ AccountingManager
 *         ครอบคลุมเทคนิคจาก Section 11: Advanced Foundry Fuzzing
 *
 * เทคนิคที่ใช้:
 *   11.1  bound() vs vm.assume()
 *   11.2  Differential Fuzzing (สูตร Management Fee)
 *   11.3  Fuzzing Complex Data Structures (Batch Deposit)
 *   11.4  Seed Dictionaries (foundry.toml ตั้งไว้แล้ว)
 *   11.5  Gas Bound Fuzzing (executeDeposit Queue ขนาดใหญ่)
 */
contract FuzzTestAccounting is testStarter, OptimismAddresses {
    using SafeERC20 for IERC20;

    address connector;
    NoyaFeeReceiver managementFeeReceiver;
    NoyaFeeReceiver performanceFeeReceiver;

    // ค่าคงที่จาก AccountingManager (private → hardcode ไว้)
    uint256 constant FEE_PRECISION      = 1e6;
    uint256 constant MANAGEMENT_MAX_FEE = 1e5;   // 10%
    uint256 constant PERFORMANCE_MAX_FEE= 5e5;   // 50%
    uint256 constant WITHDRAWAL_MAX_FEE = 5e4;   // 5%

    // depositWaitingTime = 30 min, withdrawWaitingTime = 6 hours (default)
    uint256 constant DEPOSIT_WAIT   = 30 minutes;
    uint256 constant WITHDRAW_WAIT  = 6 hours;

    // ==================== setUp ====================

    function setUp() public {
        uint256 fork = vm.createFork(RPC_URL, startingBlock);
        vm.selectFork(fork);

        vm.startPrank(owner);

        deployEverythingNormal(USDC);

        connector = address(new BaseConnector(BaseConnectorCP(registry, 0, swapHandler, noyaOracle)));
        addConnectorToRegistry(vaultId, connector);

        addTrustedTokens(vaultId, address(accountingManager), USDC);

        addTokenToChainlinkOracle(address(USDC), address(840), address(USDC_USD_FEED));
        addTokenToNoyaOracle(address(USDC), address(chainlinkOracle));

        registry.addTrustedPosition(vaultId, 0, address(accountingManager), false, false, abi.encode(USDC), "");

        managementFeeReceiver   = new NoyaFeeReceiver(address(accountingManager), baseToken, owner);
        performanceFeeReceiver  = new NoyaFeeReceiver(address(accountingManager), baseToken, owner);

        accountingManager.updateValueOracle(noyaOracle);
        vm.stopPrank();
    }

    // ================================================================
    // 11.1  bound() — Single Deposit ด้วย amount สุ่ม
    // ================================================================
    /**
     * @notice ทดสอบว่า deposit → calculateDepositShares → executeDeposit
     *         ทำงานถูกต้องสำหรับ amount ทุกค่าในกรอบที่ถูกต้อง
     *
     * Bugs ที่หาได้:
     *   - totalAWFDeposit overflow ตอน amount ใกล้ max
     *   - shares = 0 ตอน amount เล็กมาก (1 wei) → deposit สูญหายใน queue
     *   - queue index (first/last/middle) เลื่อนผิดพลาด
     */
    function test_fuzz_single_deposit_flow(uint256 _amount) public {
        // [11.1] bound() แทน vm.assume() — Fuzzer ไม่ waste run
        // ขอบบน = depositLimitPerTransaction (10e20) ที่ตั้งใน deployEverythingNormal
        _amount = bound(_amount, 1, 10e20);
        console.log("amount:", _amount);

        _dealWhale(baseToken, address(alice), address(0x1AB4973a48dc892Cd9971ECE8e01DcC7688f8F23), _amount);

        // --- deposit ---
        vm.startPrank(alice);
        SafeERC20.forceApprove(IERC20(USDC), address(accountingManager), _amount);
        accountingManager.deposit(address(alice), _amount, address(0));
        vm.stopPrank();

        // --- queue state หลัง deposit ---
        (, , , uint256 totalAWF) = accountingManager.depositQueue();
        assertEq(totalAWF, _amount, "totalAWFDeposit should equal _amount");

        // --- calculateDepositShares (onlyManager) ---
        vm.startPrank(owner);
        accountingManager.calculateDepositShares(10);

        // shares ต้อง > 0 เสมอ (ไม่งั้น user ฝากแล้วไม่ได้อะไร)
        uint256[] memory idx = new uint256[](1);
        idx[0] = 0;
        (DepositRequest[] memory items, ) = accountingManager.getQueueItems(true, idx);
        assertGt(items[0].shares, 0, "shares must > 0 otherwise deposit loss");

        // middle ต้องขยับ
        (, uint256 middle, , ) = accountingManager.depositQueue();

        // --- executeDeposit ก่อน warp ต้อง revert ---
        vm.expectRevert();
        accountingManager.executeDeposit(10, connector, "");

        // --- warp ผ่าน depositWaitingTime ---
        vm.warp(block.timestamp + DEPOSIT_WAIT + 1);
        accountingManager.executeDeposit(10, connector, "");

        // --- invariant: queue หมดสะอาด --- 
        (uint256 first, uint256 mid, uint256 last, uint256 awf) = accountingManager.depositQueue();
        assertEq(awf, 0, "totalAWFDeposit should = 0 after execute");
        assertEq(first, 1, "first must 1");
        assertEq(last, 1, "last must 1");

        // --- invariant: shares ถูก mint ให้ alice ---
        assertGt(accountingManager.balanceOf(alice), 0, "alice should equal shares");

        vm.stopPrank();
    }

    // // ================================================================
    // // 11.2  Differential Fuzzing — Management Fee Formula
    // // ================================================================
    // /**
    //  * @notice เทียบผล collectManagementFees() กับ Reference Model
    //  *         ที่เขียนแบบ "โง่แต่ถูก" — วนลูปรายวัน
    //  *
    //  * Bugs ที่หาได้:
    //  *   - การหารก่อนคูณทำให้ค่า fee ถูกตัดทิ้ง (precision loss)
    //  *   - timePassed ไม่ถูก cap ที่ 10 days
    //  *   - ค่า fee เกิน 10% ต่อปีเมื่อ totalSupply สูงมาก
    //  */
    // function test_fuzz_differential_management_fee(uint256 _depositAmount, uint256 _daysToWarp, uint32 _feeRate) public {
    //     // [11.1] bound ทุก parameter
    //     _depositAmount = bound(_depositAmount, 1e6, 10e20);
    //     // wait ระหว่าง 1–10 วัน (collectManagementFees cap ที่ 10 days)
    //     uint256 daysWarp = bound(uint256(_daysToWarp), 1, 10);
    //     // feeRate ต้องไม่เกิน MANAGEMENT_MAX_FEE = 1e5
    //     uint256 feeRate = bound(uint256(_feeRate), 0, MANAGEMENT_MAX_FEE);

    //     // --- setup: deposit + executeDeposit เพื่อ mint shares ---
    //     _dealWhale(baseToken, address(alice), address(0x1AB4973a48dc892Cd9971ECE8e01DcC7688f8F23), _depositAmount);
    //     vm.startPrank(alice);
    //     SafeERC20.forceApprove(IERC20(USDC), address(accountingManager), _depositAmount);
    //     accountingManager.deposit(address(alice), _depositAmount, address(0));
    //     vm.stopPrank();

    //     vm.startPrank(owner);
    //     accountingManager.setFees(0, 0, feeRate);                       // managementFee = feeRate
    //     accountingManager.setFeeReceivers(owner, address(performanceFeeReceiver), address(managementFeeReceiver));
    //     accountingManager.calculateDepositShares(10);
    //     vm.warp(block.timestamp + DEPOSIT_WAIT + 1);
    //     accountingManager.executeDeposit(10, connector, "");

    //     uint256 totalSharesBefore   = accountingManager.totalSupply();
    //     uint256 feeSharesBefore     = accountingManager.balanceOf(address(managementFeeReceiver))
    //                                 + accountingManager.balanceOf(address(performanceFeeReceiver))
    //                                 + accountingManager.preformanceFeeSharesWaitingForDistribution();
    //     uint256 eligibleShares      = totalSharesBefore - feeSharesBefore;

    //     // --- warp ---
    //     uint256 warpSeconds = daysWarp * 1 days + 1; // +1 เพื่อผ่าน 1 day threshold
    //     vm.warp(block.timestamp + warpSeconds);

    //     // --- เรียก Production ---
    //     (uint256 productionFee, uint256 timePassed) = accountingManager.collectManagementFees();

    //     // --- Reference Model (ตรง spec ที่ cap 10 days) ---
    //     uint256 cappedTime = timePassed; // production คืน timePassed จริงที่ใช้
    //     uint256 expectedFee = (cappedTime * feeRate * eligibleShares) / FEE_PRECISION / 365 days;

    //     // [11.2] Differential: ผลต้องตรงกันภายใน 1 wei (rounding error EVM)
    //     assertApproxEqAbs(
    //         productionFee,
    //         expectedFee,
    //         1,
    //         "Management fee != Reference Model — maybe precision loss"
    //     );

    //     vm.stopPrank();
    // }

    // // ================================================================
    // // 11.3  Fuzzing Complex Data Structures — Batch Deposit Array
    // // ================================================================
    // /**
    //  * @notice โยน Array ของ deposit amount สุ่มหลายรายการ
    //  *         แล้วตรวจ invariant ว่า queue index สอดคล้องกัน
    //  *
    //  * Bugs ที่หาได้:
    //  *   - totalAWFDeposit สะสมผิด (overflow หรือ under-count)
    //  *   - middle / last ไม่ match กับจำนวน item จริง
    //  *   - executeDeposit ข้าม item หรือ process ซ้ำ
    //  */
    // function testFuzz_BatchDepositFlow(uint256[5] memory _amounts) public {
    //     // [11.3] bound ทุก element ของ array
    //     uint256 totalDeposited = 0;
    //     uint256 validCount = 0;

    //     // Deal เผื่อไว้ก่อน (max 5 * 10e20)
    //     _dealWhale(
    //         baseToken,
    //         address(alice),
    //         address(0x1AB4973a48dc892Cd9971ECE8e01DcC7688f8F23),
    //         5 * 10e20
    //     );

    //     vm.startPrank(alice);
    //     SafeERC20.forceApprove(IERC20(USDC), address(accountingManager), 5 * 10e20);

    //     for (uint256 i = 0; i < 5; i++) {
    //         // ทุก deposit ต้องอยู่ในกรอบที่ถูกต้อง
    //         _amounts[i] = bound(_amounts[i], 1, 10e20);

    //         // ตรวจว่า total ไม่ล้น depositLimitTotalAmount ซึ่งก็ 10e20 เช่นกัน
    //         // ดังนั้นแต่ละรอบต้องตรวจ totalAssets หลัง deposit
    //         // [11.1] ใช้ vm.assume เฉพาะกรณีที่ calc ยากจริงๆ
    //         vm.assume(_amounts[i] + totalDeposited <= 10e20);

    //         accountingManager.deposit(address(alice), _amounts[i], address(0));
    //         totalDeposited += _amounts[i];
    //         validCount++;
    //     }
    //     vm.stopPrank();

    //     // --- invariant หลัง batch deposit ---
    //     (, , uint256 last, uint256 awf) = accountingManager.depositQueue();
    //     assertEq(last, validCount, "last index must equal deposit success");
    //     assertEq(awf,  totalDeposited, "totalAWFDeposit must total sum of deposit");

    //     // --- calculateDepositShares ---
    //     vm.startPrank(owner);
    //     accountingManager.calculateDepositShares(10);

    //     (, uint256 middle, , ) = accountingManager.depositQueue();
    //     assertEq(middle, validCount, "middle must equal last after calculate success");

    //     // --- executeDeposit หลัง warp ---
    //     vm.warp(block.timestamp + DEPOSIT_WAIT + 1);
    //     accountingManager.executeDeposit(uint256(validCount) + 1, connector, "");

    //     (uint256 first2, , uint256 last2, uint256 awf2) = accountingManager.depositQueue();
    //     assertEq(awf2,  0,          "totalAWFDeposit must 0 after execute all");
    //     assertEq(first2, validCount,"first must equal validCount");
    //     assertEq(last2,  validCount,"last not change");

    //     // invariant: shares ที่ alice ได้ต้อง > 0
    //     assertGt(accountingManager.balanceOf(alice), 0, "alice should receive shares");

    //     vm.stopPrank();
    // }

    // // ================================================================
    // // 11.4  Seed Dictionaries — Magic Number Boundary Test
    // // ================================================================
    // /**
    //  * @notice ทดสอบที่ขอบ "Magic Number" ของ Contract
    //  *         Foundry จะดึงค่าพวกนี้มาใส่ใน Seed Dictionary อัตโนมัติ
    //  *         เมื่อ include_storage = true / include_push_bytes = true
    //  *
    //  * Targets:
    //  *   - FEE_PRECISION = 1e6
    //  *   - WITHDRAWAL_MAX_FEE = 5e4 (ขอบสูงสุด fee ที่ setFees รับได้)
    //  *   - MANAGEMENT_MAX_FEE = 1e5
    //  *   - depositWaitingTime = 30 minutes
    //  *   - type(uint256).max
    //  *
    //  * Bugs ที่หาได้:
    //  *   - setFees ยอมรับค่าที่ควร revert (off-by-one ที่ขอบ max fee)
    //  *   - deposit ที่ amount == FEE_PRECISION ทำให้สูตรหาร logic แปลก
    //  */
    // function testFuzz_MagicNumberBoundaries(uint256 _fee) public {
    //     // [11.4] Foundry Seed Dict จะสุ่มยิง 1e5, 5e4, 1e6 มาโดยอัตโนมัติ
    //     // bound ไว้ที่เกิน max เพื่อทดสอบ revert path ด้วย
    //     _fee = bound(_fee, 0, MANAGEMENT_MAX_FEE + 1);

    //     vm.startPrank(owner);

    //     if (_fee > MANAGEMENT_MAX_FEE) {
    //         // ต้อง revert
    //         vm.expectRevert();
    //         accountingManager.setFees(0, 0, _fee);
    //     } else {
    //         // ต้องสำเร็จ — fee ถูกบันทึกถูกต้อง
    //         accountingManager.setFees(0, 0, _fee);
    //         assertEq(accountingManager.managementFee(), _fee, "managementFee save wrong");
    //     }

    //     vm.stopPrank();
    // }

    // /**
    //  * @notice ทดสอบ withdrawFee ที่ขอบ WITHDRAWAL_MAX_FEE = 5e4
    //  *         setFees(withdrawFee, performanceFee, managementFee)
    //  */
    // function testFuzz_WithdrawFeeAtBoundary(uint256 _wFee) public {
    //     _wFee = bound(_wFee, 0, WITHDRAWAL_MAX_FEE + 1);

    //     vm.startPrank(owner);

    //     if (_wFee > WITHDRAWAL_MAX_FEE) {
    //         vm.expectRevert();
    //         accountingManager.setFees(_wFee, 0, 0);
    //     } else {
    //         accountingManager.setFees(_wFee, 0, 0);
    //         assertEq(accountingManager.withdrawFee(), _wFee, "withdrawFee save wrong");
    //     }

    //     vm.stopPrank();
    // }

    // // ================================================================
    // // 11.5  Gas Bound Fuzzing — executeDeposit Queue ขนาดใหญ่
    // // ================================================================
    // /**
    //  * @notice ตรวจว่าการ executeDeposit queue ขนาดใหญ่
    //  *         ไม่เกิน Block Gas Limit (30M) — ป้องกัน Griefing/DoS
    //  *
    //  * Bugs ที่หาได้:
    //  *   - Loop ขนาดใหญ่ใน executeDeposit ทำให้ Gas เกิน Block Limit
    //  *   - Manager ไม่สามารถ flush queue ได้ในรอบเดียว = Vault ค้าง
    //  *
    //  * @dev ทดสอบที่ queueSize สูงสุด 50 เพราะแต่ละ deposit ต้อง deal
    //  *      token จาก whale (fork test) ซึ่ง gas หนักอยู่แล้ว
    //  */
    // function testFuzz_GasBound_ExecuteDeposit(uint8 _queueSize) public {
    //     // [11.5] ขนาด queue 1–50 entries
    //     uint256 queueSize = bound(uint256(_queueSize), 1, 50);
    //     uint256 perDeposit = 1e6; // 1 USDC

    //     _dealWhale(
    //         baseToken,
    //         address(alice),
    //         address(0x1AB4973a48dc892Cd9971ECE8e01DcC7688f8F23),
    //         queueSize * perDeposit
    //     );

    //     vm.startPrank(alice);
    //     SafeERC20.forceApprove(IERC20(USDC), address(accountingManager), queueSize * perDeposit);
    //     for (uint256 i = 0; i < queueSize; i++) {
    //         accountingManager.deposit(address(alice), perDeposit, address(0));
    //     }
    //     vm.stopPrank();

    //     vm.startPrank(owner);
    //     accountingManager.calculateDepositShares(queueSize + 1);
    //     vm.warp(block.timestamp + DEPOSIT_WAIT + 1);

    //     // [11.5] snapshot gas
    //     uint256 gasBefore = gasleft();
    //     accountingManager.executeDeposit(queueSize + 1, connector, "");
    //     uint256 gasUsed = gasBefore - gasleft();

    //     // Gas ต้องต่ำกว่า Ethereum Block Gas Limit (30M)
    //     assertLt(gasUsed, 30_000_000, "Gas over Block Limit — Griefing DoS ");

    //     // --- invariant: queue หมดสะอาด ---
    //     (, , , uint256 awf) = accountingManager.depositQueue();
    //     assertEq(awf, 0, "totalAWFDeposit must equal 0 after execute all");

    //     vm.stopPrank();
    // }

    // /**
    //  * @notice Gas Bound สำหรับ executeWithdraw queue ขนาดใหญ่
    //  */
    // function testFuzz_GasBound_ExecuteWithdraw(uint8 _queueSize) public {
    //     uint256 queueSize = bound(uint256(_queueSize), 1, 30);
    //     uint256 perDeposit = 1e8;

    //     // --- setup: deposit + execute ก่อน ---
    //     _dealWhale(
    //         baseToken,
    //         address(alice),
    //         address(0x1AB4973a48dc892Cd9971ECE8e01DcC7688f8F23),
    //         queueSize * perDeposit
    //     );

    //     vm.startPrank(alice);
    //     SafeERC20.forceApprove(IERC20(USDC), address(accountingManager), queueSize * perDeposit);
    //     for (uint256 i = 0; i < queueSize; i++) {
    //         accountingManager.deposit(address(alice), perDeposit, address(0));
    //     }
    //     vm.stopPrank();

    //     vm.startPrank(owner);
    //     accountingManager.calculateDepositShares(queueSize + 1);
    //     vm.warp(block.timestamp + DEPOSIT_WAIT + 1);
    //     accountingManager.executeDeposit(queueSize + 1, connector, "");

    //     // --- withdraw: alice ถอนทีละ perDeposit หลายครั้ง ---
    //     vm.stopPrank();
    //     vm.startPrank(alice);
    //     for (uint256 i = 0; i < queueSize; i++) {
    //         // shares ได้มาจาก deposit (1:1 ตอน initial)
    //         // ดึง shares ที่ยังไม่ lock
    //         uint256 available = accountingManager.balanceOf(alice)
    //                           - accountingManager.withdrawRequestsByAddress(alice);
    //         if (available < perDeposit) break;
    //         accountingManager.withdraw(perDeposit, address(alice));
    //     }
    //     vm.stopPrank();

    //     vm.startPrank(owner);
    //     accountingManager.calculateWithdrawShares(queueSize + 1);
    //     vm.warp(block.timestamp + WITHDRAW_WAIT + 1);
    //     accountingManager.startCurrentWithdrawGroup();

    //     // fulfill: bring tokens back from connector
    //     RetrieveData[] memory rd = new RetrieveData[](1);
    //     uint256 needed = accountingManager.neededAssetsForWithdraw();
    //     if (needed > 0) {
    //         rd[0] = RetrieveData(needed, connector, abi.encode(needed, ""));
    //         accountingManager.retrieveTokensForWithdraw(rd, address(0), "");
    //     }
    //     accountingManager.fulfillCurrentWithdrawGroup();

    //     // [11.5] snapshot gas สำหรับ executeWithdraw
    //     uint256 gasBefore = gasleft();
    //     accountingManager.executeWithdraw(queueSize + 1);
    //     uint256 gasUsed = gasBefore - gasleft();

    //     assertLt(gasUsed, 30_000_000, "executeWithdraw Gas over Block Limit — DoS is ");

    //     vm.stopPrank();
    // }
}


