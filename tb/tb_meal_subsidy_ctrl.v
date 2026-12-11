//=============================================================================
// tb_meal_subsidy_ctrl.v — 定向场景自检测试台
// 三个独立时钟:clk_sys=10ns clk_ctr=14ns clk_mach=6ns,验证跨时钟域券号对应。
// 覆盖:状态语义(已接单≠已出餐)、同券号去重、部分出餐、拒绝/超时归还、
//       家庭额度上限与暂缓、16 笔待结上限与槽位回收、跨营业日与服务端午夜、
//       离线暂存与补送去重、营业日对账、日额度池结转、跨域并发。
//=============================================================================
`timescale 1ns/1ps
`default_nettype none

module tb_meal_subsidy_ctrl;
    localparam VOUCHER_W=24, QTY_W=4, DAY_W=16, MP_W=8, N_MP=4, QUOTA_W=16;
    localparam FAMILY_QUOTA=64, TIMEOUT=1000;
    // 与 DUT 一致的编码
    localparam RES_ISSUED=3'd1, RES_DUPLICATE=3'd2, RES_DEFER_QUOTA=3'd3,
               RES_DEFER_FULL=3'd4, RES_INVALID=3'd5;
    localparam M_OK=3'd1, M_DUP_OK=3'd2, M_NOTFOUND=3'd3, M_INVALID=3'd4, M_CLOSED=3'd5;
    localparam OP_ACCEPT=2'd0, OP_DISPENSE=2'd1, OP_REFUSE=2'd2;
    localparam ST_NONE=3'd0, ST_AUTH=3'd1, ST_ACCEPT=3'd2, ST_DISP=3'd3,
               ST_DONE=3'd4, ST_REL=3'd5;
    localparam RSN_NONE=2'd0, RSN_REFUSED=2'd1, RSN_SOLDOUT=2'd2, RSN_TIMEOUT=2'd3;

    reg clk_sys=1'b0, clk_ctr=1'b0, clk_mach=1'b0, rst_n=1'b0;
    always #5 clk_sys  = ~clk_sys;
    always #7 clk_ctr  = ~clk_ctr;
    always #3 clk_mach = ~clk_mach;

    // 柜台域
    reg                 ctr_req=1'b0;
    reg  [VOUCHER_W-1:0] ctr_voucher=0;
    reg  [MP_W-1:0]     ctr_mp=0;
    reg  [QTY_W-1:0]    ctr_limit=0;
    wire                ctr_ack;
    wire [2:0]          ctr_result;
    // 出餐机域
    reg                 mach_req=1'b0;
    reg  [1:0]          mach_op=0;
    reg  [VOUCHER_W-1:0] mach_voucher=0;
    reg  [QTY_W-1:0]    mach_qty=0;
    reg                 mach_final=1'b0, mach_soldout=1'b0;
    wire                mach_ack;
    wire [2:0]          mach_result;
    // 结算域
    reg                 sys_day_tick=1'b0;
    reg                 batch_valid=1'b0;
    reg  [QUOTA_W-1:0]  batch_qty=0;
    reg  [N_MP-1:0]     mp_close=0, mp_offline=0;
    reg                 query_req=1'b0;
    reg  [VOUCHER_W-1:0] query_voucher=0;
    wire                query_valid;
    wire [2:0]          query_status;
    wire [QTY_W-1:0]    query_dispensed;
    wire [DAY_W-1:0]    query_day;
    wire [MP_W-1:0]     query_mp;
    wire [1:0]          query_reason;
    wire                query_pend_up;
    wire                recon_valid;
    wire [MP_W-1:0]     recon_mp;
    wire [DAY_W-1:0]    recon_day;
    wire [15:0]         recon_auth_cnt, recon_consumed, recon_released;
    wire [DAY_W-1:0]    sys_day;
    wire [4:0]          open_count;
    wire [QUOTA_W-1:0]  quota_pool, quota_avail;

    meal_subsidy_ctrl #(
        .MAX_PENDING(16), .VOUCHER_W(VOUCHER_W), .QTY_W(QTY_W), .MAX_QTY(8),
        .DAY_W(DAY_W), .MP_W(MP_W), .N_MP(N_MP), .QUOTA_W(QUOTA_W),
        .FAMILY_QUOTA(FAMILY_QUOTA), .TIMEOUT(TIMEOUT)
    ) dut (
        .rst_n(rst_n),
        .clk_ctr(clk_ctr), .ctr_req(ctr_req), .ctr_voucher(ctr_voucher),
        .ctr_mp(ctr_mp), .ctr_limit(ctr_limit), .ctr_ack(ctr_ack), .ctr_result(ctr_result),
        .clk_mach(clk_mach), .mach_req(mach_req), .mach_op(mach_op),
        .mach_voucher(mach_voucher), .mach_qty(mach_qty), .mach_final(mach_final),
        .mach_soldout(mach_soldout), .mach_ack(mach_ack), .mach_result(mach_result),
        .clk_sys(clk_sys), .sys_day_tick(sys_day_tick),
        .batch_valid(batch_valid), .batch_qty(batch_qty),
        .mp_close(mp_close), .mp_offline(mp_offline),
        .query_req(query_req), .query_voucher(query_voucher), .query_valid(query_valid),
        .query_status(query_status), .query_dispensed(query_dispensed),
        .query_day(query_day), .query_mp(query_mp), .query_reason(query_reason),
        .query_pend_up(query_pend_up),
        .recon_valid(recon_valid), .recon_mp(recon_mp), .recon_day(recon_day),
        .recon_auth_cnt(recon_auth_cnt), .recon_consumed(recon_consumed),
        .recon_released(recon_released),
        .sys_day(sys_day), .open_count(open_count),
        .quota_pool(quota_pool), .quota_avail(quota_avail)
    );

    integer errors = 0, passed = 0;

    task fail; input [8*200-1:0] msg;
        begin $display("FAIL: %0s (t=%0t)", msg, $time); errors = errors + 1; end
    endtask
    task pass; input [8*200-1:0] msg;
        begin $display("PASS: %0s", msg); passed = passed + 1; end
    endtask

    task do_reset;
        begin
            rst_n = 1'b0;
            ctr_req=0; mach_req=0; query_req=0; sys_day_tick=0;
            batch_valid=0; mp_close=0; mp_offline=0;
            repeat (10) @(negedge clk_sys);
            rst_n = 1'b1;
            repeat (10) @(negedge clk_sys);
        end
    endtask

    // 柜台刷卡授券并核对结果码
    task swipe;
        input [VOUCHER_W-1:0] v; input [MP_W-1:0] mp;
        input [QTY_W-1:0] lim;  input [2:0] exp;
        reg [8*200-1:0] msg;
        begin
            @(negedge clk_ctr);
            ctr_voucher = v; ctr_mp = mp; ctr_limit = lim; ctr_req = 1'b1;
            wait (ctr_ack === 1'b1);
            @(negedge clk_ctr);
            if (ctr_result !== exp) begin
                $sformat(msg, "swipe v=%0d mp=%0d lim=%0d -> %0d, 期望 %0d",
                         v, mp, lim, ctr_result, exp);
                fail(msg);
            end else begin
                $sformat(msg, "swipe v=%0d -> %0d", v, exp); pass(msg);
            end
            ctr_req = 1'b0;
            wait (ctr_ack === 1'b0);
            @(negedge clk_ctr);
        end
    endtask

    // 出餐机事件并核对结果码
    task mach;
        input [1:0] op; input [VOUCHER_W-1:0] v; input [QTY_W-1:0] q;
        input fin; input so; input [2:0] exp;
        reg [8*200-1:0] msg;
        begin
            @(negedge clk_mach);
            mach_op = op; mach_voucher = v; mach_qty = q;
            mach_final = fin; mach_soldout = so; mach_req = 1'b1;
            wait (mach_ack === 1'b1);
            @(negedge clk_mach);
            if (mach_result !== exp) begin
                $sformat(msg, "mach op=%0d v=%0d q=%0d fin=%0d -> %0d, 期望 %0d",
                         op, v, q, fin, mach_result, exp);
                fail(msg);
            end else begin
                $sformat(msg, "mach op=%0d v=%0d q=%0d -> %0d", op, v, q, exp); pass(msg);
            end
            mach_req = 1'b0;
            wait (mach_ack === 1'b0);
            @(negedge clk_mach);
        end
    endtask

    // 骑手查询并核对;mask[0]=份数 [1]=待补送 [2]=营业日 [3]=原因 [4]=餐点
    task qcheck;
        input [VOUCHER_W-1:0] v; input [2:0] st; input [QTY_W-1:0] disp;
        input pend; input [DAY_W-1:0] day; input [1:0] rsn;
        input [MP_W-1:0] mp; input [4:0] mask;
        reg ok; reg [8*200-1:0] msg;
        begin
            @(negedge clk_sys); query_voucher = v; query_req = 1'b1;
            @(negedge clk_sys); query_req = 1'b0;
            ok = 1'b1;
            if (query_valid !== 1'b1) ok = 1'b0;
            if (query_status !== st) ok = 1'b0;
            if (mask[0] && query_dispensed !== disp) ok = 1'b0;
            if (mask[1] && query_pend_up  !== pend) ok = 1'b0;
            if (mask[2] && query_day      !== day)  ok = 1'b0;
            if (mask[3] && query_reason   !== rsn)  ok = 1'b0;
            if (mask[4] && query_mp       !== mp)   ok = 1'b0;
            if (!ok) begin
                $sformat(msg, "query v=%0d -> st=%0d disp=%0d pend=%0d day=%0d rsn=%0d mp=%0d, 期望 st=%0d disp=%0d pend=%0d day=%0d rsn=%0d mp=%0d",
                         v, query_status, query_dispensed, query_pend_up, query_day,
                         query_reason, query_mp, st, disp, pend, day, rsn, mp);
                fail(msg);
            end else begin
                $sformat(msg, "query v=%0d -> st=%0d 符合预期", v, st); pass(msg);
            end
            @(negedge clk_sys);
        end
    endtask

    // 核对观测输出:待结笔数与可授余额
    task check_meter;
        input [4:0] oc; input [QUOTA_W-1:0] avail;
        reg [8*200-1:0] msg;
        begin
            @(negedge clk_sys);
            if (open_count !== oc || quota_avail !== avail) begin
                $sformat(msg, "计量 open=%0d avail=%0d, 期望 open=%0d avail=%0d",
                         open_count, quota_avail, oc, avail);
                fail(msg);
            end else begin
                $sformat(msg, "计量 open=%0d avail=%0d", oc, avail); pass(msg);
            end
        end
    endtask

    task batch; input [QUOTA_W-1:0] q;
        begin
            @(negedge clk_sys); batch_qty = q; batch_valid = 1'b1;
            @(negedge clk_sys); batch_valid = 1'b0;
        end
    endtask

    task tick;
        begin
            @(negedge clk_sys); sys_day_tick = 1'b1;
            @(negedge clk_sys); sys_day_tick = 1'b0;
            repeat (4) @(negedge clk_sys);
        end
    endtask

    task close_mp; input integer i;
        begin
            @(negedge clk_sys); mp_close[i] = 1'b1;
            @(negedge clk_sys); mp_close[i] = 1'b0;
        end
    endtask

    // 等待并核对对账输出(recon_valid 为单拍脉冲,此处轮询捕获)
    task check_recon;
        input [MP_W-1:0] mp; input [DAY_W-1:0] day;
        input [15:0] auth; input [15:0] con; input [15:0] rel;
        integer t; reg [8*200-1:0] msg;
        begin
            t = 0;
            while (recon_valid !== 1'b1 && t < 40) begin
                @(negedge clk_sys); t = t + 1;
            end
            if (recon_valid !== 1'b1) begin
                fail("对账输出超时");
            end else if (recon_mp !== mp || recon_day !== day ||
                         recon_auth_cnt !== auth || recon_consumed !== con ||
                         recon_released !== rel) begin
                $sformat(msg, "对账 mp=%0d day=%0d auth=%0d con=%0d rel=%0d, 期望 mp=%0d day=%0d auth=%0d con=%0d rel=%0d",
                         recon_mp, recon_day, recon_auth_cnt, recon_consumed,
                         recon_released, mp, day, auth, con, rel);
                fail(msg);
            end else begin
                $sformat(msg, "对账 mp=%0d day=%0d auth=%0d con=%0d rel=%0d",
                         mp, day, auth, con, rel);
                pass(msg);
            end
            @(negedge clk_sys);
        end
    endtask

    task wait_sys; input integer n;
        begin repeat (n) @(negedge clk_sys); end
    endtask

    // 看门狗
    initial begin
        #500000;
        $display("FAIL: 看门狗超时");
        $finish_and_return(1);
    end

    integer i;

    initial begin
        $display("==== tb_meal_subsidy_ctrl 定向场景 ====");

        // ---------- S1 基本生命周期 + 状态语义 + 同券号去重 ----------
        $display("--- S1 基本生命周期 ---");
        do_reset; batch(64);
        swipe(24'h001001, 8'd0, 4'd5, RES_ISSUED);
        qcheck(24'h001001, ST_AUTH, 0, 1'b0, 16'd1, RSN_NONE, 8'd0, 5'b11111);
        swipe(24'h001001, 8'd0, 4'd5, RES_DUPLICATE);   // 重试同券号
        check_meter(5'd1, 16'd59);
        mach(OP_ACCEPT, 24'h001001, 0, 1'b0, 1'b0, M_OK);
        qcheck(24'h001001, ST_ACCEPT, 0, 1'b0, 16'd1, RSN_NONE, 8'd0, 5'b10001);
        // 已接单不得显示成已出餐
        if (query_status === ST_DISP || query_status === ST_DONE)
            fail("已接单被显示成已出餐");
        else pass("已接单未显示成已出餐");
        mach(OP_DISPENSE, 24'h001001, 4'd3, 1'b0, 1'b0, M_OK);
        qcheck(24'h001001, ST_DISP, 4'd3, 1'b0, 16'd1, RSN_NONE, 8'd0, 5'b10001);
        mach(OP_DISPENSE, 24'h001001, 4'd5, 1'b1, 1'b0, M_OK);
        qcheck(24'h001001, ST_DONE, 4'd5, 1'b0, 16'd1, RSN_NONE, 8'd0, 5'b10001);
        check_meter(5'd0, 16'd59);                       // 只扣已交付 5 份
        mach(OP_DISPENSE, 24'h001001, 4'd5, 1'b1, 1'b0, M_CLOSED); // 终态补报
        mach(OP_ACCEPT,  24'h001001, 0, 1'b0, 1'b0, M_CLOSED);

        // ---------- S2 部分出餐 + 售罄拒绝,余量归还 ----------
        $display("--- S2 部分出餐 + 售罄拒绝 ---");
        do_reset; batch(64);
        swipe(24'h002001, 8'd0, 4'd8, RES_ISSUED);
        mach(OP_DISPENSE, 24'h002001, 4'd3, 1'b0, 1'b0, M_OK);
        mach(OP_REFUSE,   24'h002001, 0, 1'b0, 1'b1, M_OK);
        qcheck(24'h002001, ST_REL, 4'd3, 1'b0, 16'd1, RSN_SOLDOUT, 8'd0, 5'b11111);
        check_meter(5'd0, 16'd61);                       // 只扣 3 份,余 5 份归还

        // ---------- S3 超时撤销 ----------
        $display("--- S3 超时撤销 ---");
        do_reset; batch(64);
        swipe(24'h003001, 8'd0, 4'd4, RES_ISSUED);
        wait_sys(900);
        qcheck(24'h003001, ST_AUTH, 0, 1'b0, 16'd1, RSN_NONE, 8'd0, 5'b10001); // 期限未到
        wait_sys(200);                                    // 累计约 1100 拍 > TIMEOUT
        qcheck(24'h003001, ST_REL, 0, 1'b0, 16'd1, RSN_TIMEOUT, 8'd0, 5'b11111);
        check_meter(5'd0, 16'd64);                        // 额度全部归还

        // ---------- S4 额度不足暂缓 + 归还后放行 + 批次补充 ----------
        $display("--- S4 额度暂缓与恢复 ---");
        do_reset; batch(20);
        swipe(24'h004001, 8'd0, 4'd8, RES_ISSUED);
        swipe(24'h004002, 8'd0, 4'd8, RES_ISSUED);
        swipe(24'h004003, 8'd0, 4'd8, RES_DEFER_QUOTA);  // 出票前暂缓
        check_meter(5'd2, 16'd4);
        mach(OP_REFUSE, 24'h004001, 0, 1'b0, 1'b0, M_OK); // 归还 8 份
        swipe(24'h004003, 8'd0, 4'd8, RES_ISSUED);        // 重试放行
        check_meter(5'd2, 16'd4);
        batch(10);                                        // 批次补充额度
        swipe(24'h004004, 8'd0, 4'd8, RES_ISSUED);
        check_meter(5'd3, 16'd6);

        // ---------- S5 最多 16 笔待结 + 槽位回收 ----------
        $display("--- S5 16 笔待结上限 ---");
        do_reset; batch(64);
        for (i = 0; i < 16; i = i + 1)
            swipe(24'h005000 + i[23:0], i[7:0] % N_MP, 4'd2, RES_ISSUED);
        check_meter(5'd16, 16'd32);
        swipe(24'h005100, 8'd0, 4'd2, RES_DEFER_FULL);   // 第 17 笔暂缓
        mach(OP_REFUSE, 24'h005000, 0, 1'b0, 1'b0, M_OK); // 结清一笔(已补传)
        swipe(24'h005100, 8'd0, 4'd2, RES_ISSUED);        // 回收槽位后放行
        check_meter(5'd16, 16'd32);
        qcheck(24'h005000, ST_NONE, 0, 1'b0, 0, 0, 0, 5'b00000); // 旧券已回收

        // ---------- S6 跨营业日 + 服务端午夜 ----------
        $display("--- S6 跨营业日 ---");
        do_reset; batch(64);
        swipe(24'h006001, 8'd1, 4'd6, RES_ISSUED);
        qcheck(24'h006001, ST_AUTH, 0, 1'b0, 16'd1, RSN_NONE, 8'd1, 5'b11111);
        close_mp(1);                                      // 餐点1本地日 1->2
        check_recon(8'd1, 16'd0, 16'd0, 16'd0, 16'd0);    // 第 0 日空账簿
        tick;                                             // 服务端午夜
        if (sys_day !== 16'd2) fail("服务端日未切换"); else pass("服务端日切换");
        batch(64);                                        // 新一日额度批次
        swipe(24'h006002, 8'd1, 4'd1, RES_ISSUED);        // 新券记营业日 2
        qcheck(24'h006002, ST_AUTH, 0, 1'b0, 16'd2, RSN_NONE, 8'd1, 5'b11111);
        mach(OP_DISPENSE, 24'h006001, 4'd6, 1'b1, 1'b0, M_OK); // 承诺期内完成
        qcheck(24'h006001, ST_DONE, 4'd6, 1'b0, 16'd1, RSN_NONE, 8'd1, 5'b11111); // 仍记日1
        close_mp(1);                                      // 发布日 1 对账
        check_recon(8'd1, 16'd1, 16'd1, 16'd6, 16'd0);    // 跨日完成记原营业日

        // ---------- S7 离线暂存 + 恢复补送去重 ----------
        $display("--- S7 离线暂存与补报 ---");
        do_reset; batch(64);
        mp_offline = 4'b0100; wait_sys(4);                // 餐点2离线
        swipe(24'h007001, 8'd2, 4'd8, RES_ISSUED);
        qcheck(24'h007001, ST_AUTH, 0, 1'b1, 16'd1, RSN_NONE, 8'd2, 5'b11111); // 待补送
        mach(OP_ACCEPT,  24'h007001, 0, 1'b0, 1'b0, M_OK);
        mach(OP_DISPENSE, 24'h007001, 4'd3, 1'b0, 1'b0, M_OK);
        qcheck(24'h007001, ST_DISP, 4'd3, 1'b1, 16'd1, RSN_NONE, 8'd2, 5'b11111);
        mp_offline = 4'b0000; wait_sys(30);               // 恢复,补传排空
        mach(OP_ACCEPT,  24'h007001, 0, 1'b0, 1'b0, M_DUP_OK);  // 补送:重复接单
        mach(OP_DISPENSE, 24'h007001, 4'd3, 1'b0, 1'b0, M_DUP_OK); // 同进度
        mach(OP_DISPENSE, 24'h007001, 4'd2, 1'b0, 1'b0, M_DUP_OK); // 更旧进度
        mach(OP_DISPENSE, 24'h007001, 4'd6, 1'b0, 1'b0, M_OK);     // 新进度
        mach(OP_DISPENSE, 24'h007001, 4'd6, 1'b0, 1'b0, M_DUP_OK); // 重复
        swipe(24'h007001, 8'd2, 4'd8, RES_DUPLICATE);     // 柜台重发同券号
        qcheck(24'h007001, ST_DISP, 4'd6, 1'b0, 16'd1, RSN_NONE, 8'd2, 5'b11111);
        mach(OP_DISPENSE, 24'h007001, 4'd6, 1'b1, 1'b0, M_OK);   // 中断结清
        qcheck(24'h007001, ST_REL, 4'd6, 1'b0, 16'd1, RSN_REFUSED, 8'd2, 5'b11111);
        check_meter(5'd0, 16'd58);                        // 只扣 6 份

        // ---------- S8 全部餐点离线时家庭额度仍不超发 ----------
        $display("--- S8 离线不超发 ---");
        do_reset; batch(64);
        mp_offline = 4'b1111; wait_sys(4);
        for (i = 0; i < 8; i = i + 1)
            swipe(24'h008001 + i[23:0], i[7:0] % N_MP, 4'd8, RES_ISSUED);
        swipe(24'h008009, 8'd0, 4'd8, RES_DEFER_QUOTA);  // 离线各餐点共用上限
        check_meter(5'd8, 16'd0);
        mp_offline = 4'b0000; wait_sys(30);
        qcheck(24'h008001, ST_AUTH, 0, 1'b0, 16'd1, RSN_NONE, 8'd0, 5'b11111); // 已补传

        // ---------- S9 跨时钟域并发 ----------
        $display("--- S9 跨域并发 ---");
        do_reset; batch(64);
        swipe(24'h009001, 8'd0, 4'd5, RES_ISSUED);
        fork
            swipe(24'h009002, 8'd1, 4'd5, RES_ISSUED);
            begin
                mach(OP_ACCEPT,  24'h009001, 0, 1'b0, 1'b0, M_OK);
                mach(OP_DISPENSE, 24'h009001, 4'd2, 1'b0, 1'b0, M_OK);
            end
        join
        qcheck(24'h009001, ST_DISP, 4'd2, 1'b0, 16'd1, RSN_NONE, 8'd0, 5'b10001);
        qcheck(24'h009002, ST_AUTH, 0, 1'b0, 16'd1, RSN_NONE, 8'd1, 5'b10001);

        // ---------- S10 营业日对账合计 ----------
        $display("--- S10 对账合计 ---");
        do_reset; batch(64);
        swipe(24'h001101, 8'd0, 4'd8, RES_ISSUED);
        mach(OP_DISPENSE, 24'h001101, 4'd4, 1'b0, 1'b0, M_OK);
        mach(OP_DISPENSE, 24'h001101, 4'd4, 1'b1, 1'b0, M_OK); // 中断,余 4 归还
        swipe(24'h001102, 8'd0, 4'd2, RES_ISSUED);
        mach(OP_DISPENSE, 24'h001102, 4'd2, 1'b0, 1'b0, M_OK); // 足额自动结清
        close_mp(0);
        check_recon(8'd0, 16'd0, 16'd0, 16'd0, 16'd0);
        close_mp(0);
        check_recon(8'd0, 16'd1, 16'd2, 16'd6, 16'd4);   // 授2 消6 还4

        // ---------- S11 日额度池结转 ----------
        $display("--- S11 日额度池结转 ---");
        do_reset; batch(10);
        swipe(24'h001201, 8'd0, 4'd8, RES_ISSUED);
        swipe(24'h001202, 8'd0, 4'd3, RES_DEFER_QUOTA);   // 8+3>10 暂缓
        tick;                                             // 午夜:预留仍占用
        swipe(24'h001202, 8'd0, 4'd3, RES_DEFER_QUOTA);
        mach(OP_DISPENSE, 24'h001201, 4'd8, 1'b1, 1'b0, M_OK); // 当日已交付 8
        swipe(24'h001202, 8'd0, 4'd3, RES_DEFER_QUOTA);
        tick;                                             // 新一日:已交付清零
        swipe(24'h001202, 8'd0, 4'd3, RES_DEFER_QUOTA);   // 新日池=结转预留=0
        batch(10);                                        // 新批次到账
        swipe(24'h001202, 8'd0, 4'd3, RES_ISSUED);
        check_meter(5'd1, 16'd7);

        // ---------- 汇总 ----------
        $display("==== 通过 %0d 项, 失败 %0d 项 ====", passed, errors);
        $finish_and_return(errors == 0 ? 0 : 1);
    end
endmodule
`default_nettype wire
