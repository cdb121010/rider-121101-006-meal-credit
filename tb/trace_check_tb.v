//=============================================================================
// trace_check_tb.v — 来件驱动的属性校验测试台
//
// 读取 64 位来件字(格式见 samples/csv2hex.py 头注释),在三个独立时钟域
// (clk_sys=10ns clk_ctr=14ns clk_mach=6ns)上驱动 DUT,并用内置参考模型
// 逐事件核对:柜台/出餐机结果码、骑手查询状态(已接单≠已出餐)、营业日
// 归属、待补送标记、对账输出;同时每拍检查不变式:
//   待结记录 <= 16、当日额度池 <= FAMILY_QUOTA、可授余额不下溢。
// 用法: iverilog -P trace_check_tb.FILE=\"samples/xxx.hex\" ...
//=============================================================================
`timescale 1ns/1ps
`default_nettype none

module trace_check_tb;
    parameter FILE = "samples/crossday.hex";
    localparam VOUCHER_W=24, QTY_W=4, DAY_W=16, MP_W=8, N_MP=4, QUOTA_W=16;
    localparam FAMILY_QUOTA=64, TIMEOUT=1000, MAXP=16;
    localparam RES_ISSUED=3'd1, RES_DUPLICATE=3'd2, RES_DEFER_QUOTA=3'd3,
               RES_DEFER_FULL=3'd4, RES_INVALID=3'd5;
    localparam M_OK=3'd1, M_DUP_OK=3'd2, M_NOTFOUND=3'd3, M_INVALID=3'd4, M_CLOSED=3'd5;
    localparam OP_ACCEPT=2'd0, OP_DISPENSE=2'd1;
    localparam ST_NONE=3'd0, ST_AUTH=3'd1, ST_ACCEPT=3'd2, ST_DISP=3'd3,
               ST_DONE=3'd4, ST_REL=3'd5;

    reg clk_sys=1'b0, clk_ctr=1'b0, clk_mach=1'b0, rst_n=1'b0;
    always #5 clk_sys  = ~clk_sys;
    always #7 clk_ctr  = ~clk_ctr;
    always #3 clk_mach = ~clk_mach;

    reg                 ctr_req=1'b0;
    reg  [VOUCHER_W-1:0] ctr_voucher=0;
    reg  [MP_W-1:0]     ctr_mp=0;
    reg  [QTY_W-1:0]    ctr_limit=0;
    wire                ctr_ack;
    wire [2:0]          ctr_result;
    reg                 mach_req=1'b0;
    reg  [1:0]          mach_op=0;
    reg  [VOUCHER_W-1:0] mach_voucher=0;
    reg  [QTY_W-1:0]    mach_qty=0;
    reg                 mach_final=1'b0, mach_soldout=1'b0;
    wire                mach_ack;
    wire [2:0]          mach_result;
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
        .MAX_PENDING(MAXP), .VOUCHER_W(VOUCHER_W), .QTY_W(QTY_W), .MAX_QTY(8),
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

    reg [63:0] rom [0:63];
    initial $readmemh(FILE, rom);

    integer errors = 0, passed = 0;
    integer cyc = 0;
    always @(posedge clk_sys) cyc = cyc + 1;

    // ---------------- 参考模型 ----------------
    reg        m_valid [0:31];
    reg [23:0] m_vouch [0:31];
    reg [7:0]  m_mp    [0:31];
    reg [15:0] m_day   [0:31];
    reg [3:0]  m_limit [0:31];
    reg [3:0]  m_disp  [0:31];
    reg [1:0]  m_state [0:31];   // 0待结 1完成 2释放
    reg        m_acc   [0:31];
    reg [1:0]  m_reason[0:31];
    reg        m_toff  [0:31];   // 离线期间产生/变更过
    integer m_n;
    integer m_pool, m_rsv, m_cons;
    integer m_mpday [0:N_MP-1];
    integer m_off   [0:N_MP-1];
    integer m_lrec  [0:N_MP-1];  // 最近一次恢复联网的拍
    integer mb_cur_auth  [0:N_MP-1];
    integer mb_cur_con   [0:N_MP-1];
    integer mb_cur_rel   [0:N_MP-1];
    integer mb_prev_auth [0:N_MP-1];
    integer mb_prev_con  [0:N_MP-1];
    integer mb_prev_rel  [0:N_MP-1];

    function integer ffind; input [23:0] v; integer j;
        begin
            ffind = -1;
            for (j = 0; j < 32; j = j + 1)
                if (m_valid[j] && m_vouch[j] == v) ffind = j;
        end
    endfunction

    function integer fopen; input dummy; integer j;
        begin
            fopen = 0;
            for (j = 0; j < 32; j = j + 1)
                if (m_valid[j] && m_state[j] == 0) fopen = fopen + 1;
        end
    endfunction

    function [2:0] fstatus; input integer idx;
        begin
            if (idx < 0)                    fstatus = ST_NONE;
            else if (m_state[idx] == 2'd1)  fstatus = ST_DONE;
            else if (m_state[idx] == 2'd2)  fstatus = ST_REL;
            else if (m_disp[idx] != 0)      fstatus = ST_DISP;
            else if (m_acc[idx])            fstatus = ST_ACCEPT;
            else                            fstatus = ST_AUTH;
        end
    endfunction

    task fail; input [8*200-1:0] msg;
        begin $display("FAIL[%0s]: %0s (t=%0t)", FILE, msg, $time); errors = errors + 1; end
    endtask
    task pass; input [8*200-1:0] msg;
        begin $display("PASS[%0s]: %0s", FILE, msg); passed = passed + 1; end
    endtask

    // ---------------- DUT 驱动原语 ----------------
    task do_swipe;
        input [23:0] v; input [7:0] mp; input [3:0] lim; output [2:0] res;
        begin
            @(negedge clk_ctr);
            ctr_voucher = v; ctr_mp = mp; ctr_limit = lim; ctr_req = 1'b1;
            wait (ctr_ack === 1'b1);
            @(negedge clk_ctr); res = ctr_result;
            ctr_req = 1'b0;
            wait (ctr_ack === 1'b0);
            @(negedge clk_ctr);
        end
    endtask

    task do_mach;
        input [1:0] op; input [23:0] v; input [3:0] q;
        input fin; input so; output [2:0] res;
        begin
            @(negedge clk_mach);
            mach_op = op; mach_voucher = v; mach_qty = q;
            mach_final = fin; mach_soldout = so; mach_req = 1'b1;
            wait (mach_ack === 1'b1);
            @(negedge clk_mach); res = mach_result;
            mach_req = 1'b0;
            wait (mach_ack === 1'b0);
            @(negedge clk_mach);
        end
    endtask

    reg [2:0]  q_st;
    reg [3:0]  q_disp;
    reg [15:0] q_day;
    reg [7:0]  q_mp;
    reg [1:0]  q_rsn;
    reg        q_pend;
    reg [15:0] m_avail_snap;
    reg [4:0]  m_open_snap;
    task do_query; input [23:0] v;
        begin
            @(negedge clk_sys); query_voucher = v; query_req = 1'b1;
            @(negedge clk_sys); query_req = 1'b0;
            q_st = query_status; q_disp = query_dispensed; q_day = query_day;
            q_mp = query_mp; q_rsn = query_reason; q_pend = query_pend_up;
            m_avail_snap = quota_avail; m_open_snap = open_count;
            @(negedge clk_sys);
        end
    endtask

    // ---------------- 事件应用(模型先判期望,再驱动 DUT 比对) ----------------
    task ev_batch; input [15:0] q;
        reg [8*200-1:0] msg;
        begin
            @(negedge clk_sys); batch_qty = q; batch_valid = 1'b1;
            @(negedge clk_sys); batch_valid = 1'b0;
            if (m_pool + q > FAMILY_QUOTA) m_pool = FAMILY_QUOTA;
            else                           m_pool = m_pool + q;
            $sformat(msg, "批次 +%0d 份, 池=%0d", q, m_pool); pass(msg);
        end
    endtask

    task ev_swipe; input [23:0] v; input [7:0] mp; input [3:0] lim;
        integer idx; reg [2:0] exp, res; reg [8*200-1:0] msg;
        begin
            idx = ffind(v);
            if (lim == 0 || lim > 8 || mp >= N_MP)        exp = RES_INVALID;
            else if (idx >= 0)                            exp = RES_DUPLICATE;
            else if (m_rsv + m_cons + lim > m_pool)       exp = RES_DEFER_QUOTA;
            else if (m_n >= MAXP)                         exp = RES_DEFER_FULL;
            else                                          exp = RES_ISSUED;
            do_swipe(v, mp, lim, res);
            if (res !== exp) begin
                $sformat(msg, "刷卡 v=%0d 结果=%0d 期望=%0d", v, res, exp); fail(msg);
            end else begin
                $sformat(msg, "刷卡 v=%0d mp=%0d lim=%0d -> %0d", v, mp, lim, res); pass(msg);
            end
            if (exp == RES_ISSUED) begin
                m_valid[m_n] = 1'b1; m_vouch[m_n] = v; m_mp[m_n] = mp;
                m_day[m_n] = m_mpday[mp]; m_limit[m_n] = lim; m_disp[m_n] = 0;
                m_state[m_n] = 0; m_acc[m_n] = 0; m_reason[m_n] = 0;
                m_toff[m_n] = (m_off[mp] != 0);
                m_n = m_n + 1; m_rsv = m_rsv + lim;
                mb_cur_auth[mp] = mb_cur_auth[mp] + 1;
            end
        end
    endtask

    task ev_accept; input [23:0] v;
        integer idx; reg [2:0] exp, res; reg [8*200-1:0] msg;
        begin
            idx = ffind(v);
            if (idx < 0)               exp = M_NOTFOUND;
            else if (m_state[idx] != 0) exp = M_CLOSED;
            else if (m_acc[idx])       exp = M_DUP_OK;
            else                       exp = M_OK;
            do_mach(OP_ACCEPT, v, 0, 1'b0, 1'b0, res);
            if (res !== exp) begin
                $sformat(msg, "接单 v=%0d 结果=%0d 期望=%0d", v, res, exp); fail(msg);
            end else begin
                $sformat(msg, "接单 v=%0d -> %0d", v, res); pass(msg);
            end
            if (idx >= 0 && m_state[idx] == 0) begin
                m_acc[idx] = 1'b1;
                if (m_off[m_mp[idx]] != 0) m_toff[idx] = 1'b1;
            end
        end
    endtask

    task ev_dispense; input [23:0] v; input [3:0] qty; input fin; input so;
        integer idx; reg [2:0] exp, res;
        integer eff, delta, remain; reg finalize; reg [8*200-1:0] msg;
        begin
            idx = ffind(v);
            if (idx < 0)                          exp = M_NOTFOUND;
            else if (m_state[idx] != 0)           exp = M_CLOSED;
            else if (qty > m_limit[idx])          exp = M_INVALID;
            else if (qty <= m_disp[idx] && !fin)  exp = M_DUP_OK;
            else                                  exp = M_OK;
            do_mach(OP_DISPENSE, v, qty, fin, so, res);
            if (res !== exp) begin
                $sformat(msg, "出餐 v=%0d 累计=%0d fin=%0d 结果=%0d 期望=%0d",
                         v, qty, fin, res, exp);
                fail(msg);
            end else begin
                $sformat(msg, "出餐 v=%0d 累计=%0d fin=%0d -> %0d", v, qty, fin, res);
                pass(msg);
            end
            if (exp == M_OK) begin
                eff      = (qty > m_disp[idx]) ? qty : m_disp[idx];
                delta    = eff - m_disp[idx];
                remain   = m_limit[idx] - eff;
                finalize = fin || (eff == m_limit[idx]);
                m_cons = m_cons + delta;
                m_rsv  = m_rsv - delta;
                if (m_day[idx] == m_mpday[m_mp[idx]])
                    mb_cur_con[m_mp[idx]] = mb_cur_con[m_mp[idx]] + delta;
                else
                    mb_prev_con[m_mp[idx]] = mb_prev_con[m_mp[idx]] + delta;
                m_disp[idx] = eff[3:0]; m_acc[idx] = 1'b1;
                if (finalize) begin
                    m_rsv = m_rsv - remain;
                    if (m_day[idx] == m_mpday[m_mp[idx]])
                        mb_cur_rel[m_mp[idx]] = mb_cur_rel[m_mp[idx]] + remain;
                    else
                        mb_prev_rel[m_mp[idx]] = mb_prev_rel[m_mp[idx]] + remain;
                    if (eff == m_limit[idx]) m_state[idx] = 2'd1;
                    else begin
                        m_state[idx]  = 2'd2;
                        m_reason[idx] = so ? 2'd2 : 2'd1;
                    end
                end
                if (m_off[m_mp[idx]] != 0) m_toff[idx] = 1'b1;
            end
        end
    endtask

    task ev_close; input [7:0] mp;
        integer e_day, e_auth, e_con, e_rel, t; reg [8*200-1:0] msg;
        begin
            e_day  = m_mpday[mp] - 1;
            e_auth = mb_prev_auth[mp]; e_con = mb_prev_con[mp]; e_rel = mb_prev_rel[mp];
            @(negedge clk_sys); mp_close[mp] = 1'b1;
            @(negedge clk_sys); mp_close[mp] = 1'b0;
            t = 0;
            while (recon_valid !== 1'b1 && t < 40) begin
                @(negedge clk_sys); t = t + 1;
            end
            if (recon_valid !== 1'b1) begin
                $sformat(msg, "关店 mp=%0d 对账输出超时", mp); fail(msg);
            end else if (recon_mp !== mp || recon_day !== e_day[15:0] ||
                         recon_auth_cnt !== e_auth[15:0] || recon_consumed !== e_con[15:0] ||
                         recon_released !== e_rel[15:0]) begin
                $sformat(msg, "对账 mp=%0d day=%0d auth=%0d con=%0d rel=%0d, 期望 day=%0d auth=%0d con=%0d rel=%0d",
                         recon_mp, recon_day, recon_auth_cnt, recon_consumed,
                         recon_released, e_day, e_auth, e_con, e_rel);
                fail(msg);
            end else begin
                $sformat(msg, "对账 mp=%0d day=%0d auth=%0d con=%0d rel=%0d",
                         mp, e_day, e_auth, e_con, e_rel);
                pass(msg);
            end
            mb_prev_auth[mp] = mb_cur_auth[mp];
            mb_prev_con[mp]  = mb_cur_con[mp];
            mb_prev_rel[mp]  = mb_cur_rel[mp];
            mb_cur_auth[mp]  = 0; mb_cur_con[mp] = 0; mb_cur_rel[mp] = 0;
            m_mpday[mp]      = m_mpday[mp] + 1;
            @(negedge clk_sys);
        end
    endtask

    task ev_tick;
        reg [8*200-1:0] msg;
        begin
            @(negedge clk_sys); sys_day_tick = 1'b1;
            @(negedge clk_sys); sys_day_tick = 1'b0;
            m_pool = m_rsv; m_cons = 0;
            repeat (3) @(negedge clk_sys);
            $sformat(msg, "服务端午夜, 结转池=%0d", m_pool); pass(msg);
        end
    endtask

    task ev_offline; input [7:0] mp; input flag;
        reg [8*200-1:0] msg;
        begin
            @(negedge clk_sys); mp_offline[mp] = flag;
            m_off[mp] = flag;
            if (!flag) m_lrec[mp] = cyc;
            repeat (4) @(negedge clk_sys);
            $sformat(msg, "餐点%0d %0s", mp, flag ? "离线" : "恢复"); pass(msg);
        end
    endtask

    task ev_query; input [23:0] v;
        integer idx; reg [2:0] est; reg bad; reg [8*200-1:0] msg;
        begin
            idx = ffind(v);
            est = fstatus(idx);
            do_query(v);
            bad = 1'b0;
            if (q_st !== est) bad = 1'b1;
            if (idx >= 0) begin
                if (q_disp !== m_disp[idx])  bad = 1'b1;
                if (q_day  !== m_day[idx])   bad = 1'b1;
                if (q_mp   !== m_mp[idx])    bad = 1'b1;
                if (q_rsn  !== m_reason[idx]) bad = 1'b1;
                // 待补送:离线中必为1;恢复后给 15 拍补传窗口;其余必为0
                if (!m_toff[idx]) begin
                    if (q_pend !== 1'b0) bad = 1'b1;
                end else if (m_off[m_mp[idx]] != 0) begin
                    if (q_pend !== 1'b1) bad = 1'b1;
                end else if (cyc - m_lrec[m_mp[idx]] > 15) begin
                    if (q_pend !== 1'b0) bad = 1'b1;
                end
            end
            if (m_avail_snap !== (m_pool - m_rsv - m_cons)) bad = 1'b1;
            if (m_open_snap !== fopen(0)) bad = 1'b1;
            if (bad) begin
                $sformat(msg, "查询 v=%0d: st=%0d disp=%0d day=%0d mp=%0d rsn=%0d pend=%0d avail=%0d open=%0d, 模型 st=%0d disp=%0d day=%0d rsn=%0d avail=%0d open=%0d",
                         v, q_st, q_disp, q_day, q_mp, q_rsn, q_pend,
                         m_avail_snap, m_open_snap, est,
                         (idx >= 0) ? m_disp[idx] : 0, (idx >= 0) ? m_day[idx] : 0,
                         (idx >= 0) ? m_reason[idx] : 0,
                         m_pool - m_rsv - m_cons, fopen(0));
                fail(msg);
            end else begin
                $sformat(msg, "查询 v=%0d -> st=%0d disp=%0d day=%0d pend=%0d 符合模型",
                         v, q_st, q_disp, q_day, q_pend);
                pass(msg);
            end
        end
    endtask

    task apply; input [7:0] typ; input [15:0] a; input [15:0] b;
        reg [8*200-1:0] msg;
        begin
            case (typ)
                8'd1: ev_batch(a);
                8'd2: ev_swipe({8'h00, a}, b[15:8], b[3:0]);
                8'd3: ev_accept({8'h00, a});
                8'd4: ev_dispense({8'h00, a}, b[3:0], b[8], b[9]);
                8'd5: if (a == 16'h00ff) ev_tick;
                      else if (a[7:0] < N_MP) ev_close(a[7:0]);
                      else begin $sformat(msg, "非法关店 A=%0d", a); fail(msg); end
                8'd6: if (a[7:0] < N_MP) ev_offline(a[7:0], b[0]);
                      else begin $sformat(msg, "非法断网 A=%0d", a); fail(msg); end
                8'd7: ev_query({8'h00, a});
                default: begin $sformat(msg, "未知事件类型 %0d", typ); fail(msg); end
            endcase
        end
    endtask

    // ---------------- 不变式:每拍检查 ----------------
    always @(posedge clk_sys) begin
        if (rst_n) begin
            if (open_count > MAXP) begin
                $display("FAIL[%0s]: 待结记录超上限 open=%0d (t=%0t)", FILE, open_count, $time);
                errors = errors + 1;
            end
            if (quota_pool > FAMILY_QUOTA) begin
                $display("FAIL[%0s]: 额度池超家庭上限 pool=%0d (t=%0t)", FILE, quota_pool, $time);
                errors = errors + 1;
            end
            if (quota_avail > FAMILY_QUOTA) begin
                $display("FAIL[%0s]: 可授余额下溢回绕 avail=%0d (t=%0t)", FILE, quota_avail, $time);
                errors = errors + 1;
            end
        end
    end

    integer i;
    reg [63:0] w;

    initial begin
        #2000000;
        $display("FAIL[%0s]: 看门狗超时", FILE);
        $finish_and_return(1);
    end

    initial begin
        for (i = 0; i < 32; i = i + 1) begin
            m_valid[i] = 0; m_vouch[i] = 0; m_mp[i] = 0; m_day[i] = 0;
            m_limit[i] = 0; m_disp[i] = 0; m_state[i] = 0; m_acc[i] = 0;
            m_reason[i] = 0; m_toff[i] = 0;
        end
        m_n = 0; m_pool = 0; m_rsv = 0; m_cons = 0;
        for (i = 0; i < N_MP; i = i + 1) begin
            m_mpday[i] = 1; m_off[i] = 0; m_lrec[i] = -1000;
            mb_cur_auth[i] = 0; mb_cur_con[i] = 0; mb_cur_rel[i] = 0;
            mb_prev_auth[i] = 0; mb_prev_con[i] = 0; mb_prev_rel[i] = 0;
        end

        rst_n = 1'b0;
        repeat (10) @(negedge clk_sys);
        rst_n = 1'b1;
        repeat (10) @(negedge clk_sys);

        $display("==== trace_check_tb 来件 %0s ====", FILE);
        for (i = 0; i < 64; i = i + 1) begin
            w = rom[i];
            if (w[47:40] != 8'd0) begin
                repeat (w[63:56]) @(posedge clk_sys);
                apply(w[47:40], w[39:24], w[23:8]);
            end
        end
        repeat (40) @(posedge clk_sys);
        $display("==== %0s: 通过 %0d 项, 失败 %0d 项 ====", FILE, passed, errors);
        $finish_and_return(errors == 0 ? 0 : 1);
    end
endmodule
`default_nettype wire
