//=============================================================================
// meal_subsidy_ctrl.v
//
// 骑手工作餐补助控制器:柜台授券 + 出餐机确认 + 营业日对账。
//
// 三个时钟域:
//   clk_ctr  柜台域   —— 刷卡授券请求(券号由柜台终端按已授窗口分配,重试同号)
//   clk_mach 出餐机域 —— 接单 / 累计出餐回执 / 拒绝(售罄或中断)
//   clk_sys  结算域   —— 待结记录、家庭日额度池、各餐点本地营业日账簿、
//                        超时撤销、离线暂存与补送去重、骑手查询、对账输出
//
// 跨域请求一律使用四相握手:数据在 req 拉高期间保持稳定(MCP),控制信号经
// 两级触发器同步,因此券号等多比特总线可安全穿越时钟域。
//
// 关键语义:
//   * 每笔授权记录 券号/餐点/营业日/限额;营业日取授权时刻该餐点本地日,
//     之后不因服务端午夜或本地关店而改记到第二日。
//   * 家庭日额度池 pool 由额度批次授予且永不超过 FAMILY_QUOTA;授权前检查
//     rsv_open+consumed_today+limit <= pool,不足则在出票前明确暂缓(DEFER)。
//     所有餐点共用同一结算核,各自离线不会造成超发。
//   * 出餐回执携带"累计已出份数":同进度或更旧进度的补报幂等(DUP_OK),
//     只按增量扣减额度;final 或累计=限额时结清,未交付余量立即归还。
//   * 明确拒绝(售罄/中断)或超过承诺期限 TIMEOUT 未结清 -> 释放剩余额度。
//   * 餐点离线期间产生/变更的记录置"待补送",恢复后逐笔补传;待结记录
//     最多 MAX_PENDING(16) 笔,已结清且已补传的记录可被新授权回收槽位。
//   * 骑手查询状态: 0无 1已授权 2已接单 3出餐中(部分) 4已出餐完成 5已释放,
//     "已接单"与"已出餐"严格区分;pend_up 表示待补送。
//=============================================================================
`default_nettype none

module meal_subsidy_ctrl #(
    parameter MAX_PENDING  = 16,   // 最多待结记录数
    parameter VOUCHER_W    = 24,   // 券号位宽(protocol.md)
    parameter QTY_W        = 4,    // 份数位宽
    parameter MAX_QTY      = 8,    // 单券份数上限(protocol.md)
    parameter DAY_W        = 16,   // 营业日位宽
    parameter MP_W         = 8,    // 餐点编号位宽
    parameter N_MP         = 4,    // 跟踪的餐点数量(可更换)
    parameter QUOTA_W      = 16,   // 额度计数位宽
    parameter FAMILY_QUOTA = 64,   // 当日家庭额度上限,份(可更换)
    parameter TIMEOUT      = 200   // 承诺完成期限,clk_sys 拍
)(
    input  wire                 rst_n,

    // ---------------- 柜台时钟域 ----------------
    input  wire                 clk_ctr,
    input  wire                 ctr_req,        // 四相握手请求
    input  wire [VOUCHER_W-1:0] ctr_voucher,    // 券号(重试时保持不变)
    input  wire [MP_W-1:0]      ctr_mp,         // 餐点编号
    input  wire [QTY_W-1:0]     ctr_limit,      // 本券限额(份)
    output reg                  ctr_ack,
    output reg  [2:0]           ctr_result,     // 见 RES_*

    // ---------------- 出餐机时钟域 ----------------
    input  wire                 clk_mach,
    input  wire                 mach_req,
    input  wire [1:0]           mach_op,        // 0=接单 1=出餐回执 2=拒绝
    input  wire [VOUCHER_W-1:0] mach_voucher,
    input  wire [QTY_W-1:0]     mach_qty,       // 累计已出份数
    input  wire                 mach_final,     // 本券出餐结束(释放余量)
    input  wire                 mach_soldout,   // 结束原因:1=售罄 0=中断/拒绝
    output reg                  mach_ack,
    output reg  [2:0]           mach_result,    // 见 MRES_*

    // ---------------- 结算/服务端时钟域 ----------------
    input  wire                 clk_sys,
    input  wire                 sys_day_tick,   // 服务端午夜脉冲
    input  wire                 batch_valid,    // 额度批次(进入当日授予池)
    input  wire [QUOTA_W-1:0]   batch_qty,
    input  wire [N_MP-1:0]      mp_close,       // 各餐点本地关店脉冲
    input  wire [N_MP-1:0]      mp_offline,     // 各餐点离线状态

    // 骑手查询(结算域)
    input  wire                 query_req,
    input  wire [VOUCHER_W-1:0] query_voucher,
    output reg                  query_valid,
    output reg  [2:0]           query_status,   // 见 ST_*
    output reg  [QTY_W-1:0]     query_dispensed,// 已交付份数
    output reg  [DAY_W-1:0]     query_day,      // 授权时营业日
    output reg  [MP_W-1:0]      query_mp,
    output reg  [1:0]           query_reason,   // 释放原因,见 RSN_*
    output reg                  query_pend_up,  // 待补送

    // 营业日对账输出(关店时发布上一已结营业日账簿)
    output reg                  recon_valid,
    output reg  [MP_W-1:0]      recon_mp,
    output reg  [DAY_W-1:0]     recon_day,
    output reg  [15:0]          recon_auth_cnt, // 授权笔数
    output reg  [15:0]          recon_consumed, // 已出餐份数
    output reg  [15:0]          recon_released, // 已归还份数

    // 观测输出
    output wire [DAY_W-1:0]     sys_day,        // 服务端日
    output wire [4:0]           open_count,     // 当前待结记录数(<=16)
    output wire [QUOTA_W-1:0]   quota_pool,     // 当日已授额度池
    output wire [QUOTA_W-1:0]   quota_avail     // 池内可授余额
);

    // ---- 柜台结果码 ----
    localparam RES_ISSUED      = 3'd1;  // 已出票
    localparam RES_DUPLICATE   = 3'd2;  // 同券号重试,未重复出票
    localparam RES_DEFER_QUOTA = 3'd3;  // 额度不足,出票前暂缓
    localparam RES_DEFER_FULL  = 3'd4;  // 待结记录已满,暂缓
    localparam RES_INVALID     = 3'd5;  // 参数非法
    // ---- 出餐机结果码 ----
    localparam MRES_OK       = 3'd1;
    localparam MRES_DUP_OK   = 3'd2;    // 同进度/更旧进度补报,幂等忽略
    localparam MRES_NOTFOUND = 3'd3;
    localparam MRES_INVALID  = 3'd4;
    localparam MRES_CLOSED   = 3'd5;    // 记录已结清(终态补报)
    // ---- 出餐机操作 ----
    localparam OP_ACCEPT   = 2'd0;
    localparam OP_DISPENSE = 2'd1;
    localparam OP_REFUSE   = 2'd2;
    // ---- 记录状态 ----
    localparam RC_OPEN      = 2'd0;     // 待结
    localparam RC_COMPLETED = 2'd1;     // 已出餐完成
    localparam RC_RELEASED  = 2'd2;     // 已释放(余量已归还)
    // ---- 查询状态 ----
    localparam ST_NONE       = 3'd0;
    localparam ST_AUTHORIZED = 3'd1;
    localparam ST_ACCEPTED   = 3'd2;
    localparam ST_DISPENSED  = 3'd3;
    localparam ST_COMPLETED  = 3'd4;
    localparam ST_RELEASED   = 3'd5;
    // ---- 释放原因 ----
    localparam RSN_NONE    = 2'd0;
    localparam RSN_REFUSED = 2'd1;
    localparam RSN_SOLDOUT = 2'd2;
    localparam RSN_TIMEOUT = 2'd3;

    localparam [QUOTA_W-1:0] FAMILY_QUOTA_C = FAMILY_QUOTA[QUOTA_W-1:0];
    localparam [15:0]        TIMEOUT_C      = TIMEOUT[15:0];

    // ---------------- 待结记录槽位(结算域) ----------------
    reg                 s_valid    [0:MAX_PENDING-1];
    reg  [VOUCHER_W-1:0] s_voucher [0:MAX_PENDING-1];
    reg  [MP_W-1:0]     s_mp       [0:MAX_PENDING-1];
    reg  [DAY_W-1:0]    s_day      [0:MAX_PENDING-1];
    reg  [QTY_W-1:0]    s_limit    [0:MAX_PENDING-1];
    reg  [QTY_W-1:0]    s_disp     [0:MAX_PENDING-1]; // 累计已交付
    reg  [1:0]          s_state    [0:MAX_PENDING-1];
    reg                 s_accepted [0:MAX_PENDING-1];
    reg  [1:0]          s_reason   [0:MAX_PENDING-1];
    reg                 s_pendup   [0:MAX_PENDING-1]; // 待补送
    reg  [15:0]         s_age      [0:MAX_PENDING-1]; // 授权后经过的 clk_sys 拍

    // ---------------- 营业日账簿(每餐点当前/上一 两代) ----------------
    reg  [15:0]         bk_cur_auth  [0:N_MP-1];
    reg  [15:0]         bk_cur_con   [0:N_MP-1];
    reg  [15:0]         bk_cur_rel   [0:N_MP-1];
    reg  [15:0]         bk_prev_auth [0:N_MP-1];
    reg  [15:0]         bk_prev_con  [0:N_MP-1];
    reg  [15:0]         bk_prev_rel  [0:N_MP-1];
    reg  [DAY_W-1:0]    mp_day_r     [0:N_MP-1];      // 餐点本地营业日

    // ---------------- 额度与日期 ----------------
    reg  [QUOTA_W-1:0]  pool;         // 当日已授额度池(<= FAMILY_QUOTA)
    reg  [QUOTA_W-1:0]  rsv_open;     // 未结记录预留份数合计
    reg  [QUOTA_W-1:0]  cons_today;   // 当日已交付份数
    reg  [DAY_W-1:0]    sys_day_r;    // 服务端日

    // ---------------- 跨域命令寄存 ----------------
    reg                 ctr_cmd_pend;
    reg  [VOUCHER_W-1:0] c_voucher;
    reg  [MP_W-1:0]     c_mp;
    reg  [QTY_W-1:0]    c_limit;
    reg                 mach_cmd_pend;
    reg  [VOUCHER_W-1:0] m_voucher;
    reg  [1:0]          m_op;
    reg  [QTY_W-1:0]    m_qty;
    reg                 m_final;
    reg                 m_soldout;

    reg  [2:0]          ctr_result_sys;
    reg  [2:0]          mach_result_sys;
    reg                 ctr_ack_sys;
    reg                 mach_ack_sys;

    // ---------------- 同步器 ----------------
    reg                 ctr_req_s1,  ctr_req_s2,  ctr_req_s2d;
    reg                 mach_req_s1, mach_req_s2, mach_req_s2d;
    reg                 tick_s1, tick_s2, tick_s2d;
    reg  [N_MP-1:0]     close_s1, close_s2, close_s2d;
    reg  [N_MP-1:0]     offl_s1, offl_s2;
    reg                 ack_c_s1, ack_c_s2, ack_c_s2d;
    reg                 ack_m_s1, ack_m_s2, ack_m_s2d;

    integer r;
    integer m;
    integer k;

    // ================= 组合逻辑:槽位查找 =================
    reg        dup_found;   reg [4:0] dup_idx;    // 授券去重
    reg        free_found;  reg [4:0] free_idx;   // 空槽
    reg        evict_found; reg [4:0] evict_idx;  // 可回收(已终态且已补传)
    reg        m_found;     reg [4:0] m_idx;      // 出餐机事件目标
    reg        to_found;    reg [4:0] to_idx;     // 超时候选
    reg        up_found;    reg [4:0] up_idx;     // 补传候选
    reg        q_found;     reg [4:0] q_idx;      // 查询目标
    reg  [4:0] open_cnt_c;                        // 待结笔数

    always @* begin
        dup_found   = 1'b0; dup_idx   = 5'd0;
        free_found  = 1'b0; free_idx  = 5'd0;
        evict_found = 1'b0; evict_idx = 5'd0;
        m_found     = 1'b0; m_idx     = 5'd0;
        to_found    = 1'b0; to_idx    = 5'd0;
        up_found    = 1'b0; up_idx    = 5'd0;
        q_found     = 1'b0; q_idx     = 5'd0;
        open_cnt_c  = 5'd0;
        for (k = MAX_PENDING-1; k >= 0; k = k - 1) begin
            if (s_valid[k]) begin
                if (s_voucher[k] == c_voucher)     begin dup_found = 1'b1; dup_idx = k[4:0]; end
                if (s_voucher[k] == m_voucher)     begin m_found   = 1'b1; m_idx   = k[4:0]; end
                if (s_voucher[k] == query_voucher) begin q_found   = 1'b1; q_idx   = k[4:0]; end
                if (s_state[k] == RC_OPEN) begin
                    open_cnt_c = open_cnt_c + 5'd1;
                    if (s_age[k] >= TIMEOUT_C) begin to_found = 1'b1; to_idx = k[4:0]; end
                end
                if ((s_state[k] != RC_OPEN) && !s_pendup[k]) begin
                    evict_found = 1'b1; evict_idx = k[4:0];
                end
                if (s_pendup[k] && !offl_s2[s_mp[k]]) begin
                    up_found = 1'b1; up_idx = k[4:0];
                end
            end else begin
                free_found = 1'b1; free_idx = k[4:0];
            end
        end
    end

    wire        alloc_ok  = free_found | evict_found;
    wire [4:0]  alloc_idx = free_found ? free_idx : evict_idx;

    // 额度核算:预留 + 当日已交付 = 已占用;授权前须满足 占用+新限额 <= 池
    wire [QUOTA_W-1:0] held     = rsv_open + cons_today;
    wire [QUOTA_W:0]   auth_sum = {1'b0, rsv_open} + {1'b0, cons_today}
                                + {{(QUOTA_W-QTY_W+1){1'b0}}, c_limit};
    wire [QUOTA_W:0]   pool_w   = {1'b0, pool};
    wire [QUOTA_W:0]   batch_sum= {1'b0, pool} + {1'b0, batch_qty};

    // 出餐回执的组合核算(仅在 mach_cmd_pend && m_found 时有意义)
    reg  [QTY_W-1:0] eff_qty;   // 本回执生效后的累计交付
    reg  [QTY_W-1:0] d_delta;   // 本次新增交付
    reg  [QTY_W-1:0] d_remain;  // 结清时需归还的余量
    reg              d_finalize;
    always @* begin
        eff_qty    = (m_qty > s_disp[m_idx]) ? m_qty : s_disp[m_idx];
        d_delta    = eff_qty - s_disp[m_idx];
        d_remain   = s_limit[m_idx] - eff_qty;
        d_finalize = m_final || (eff_qty == s_limit[m_idx]);
    end

    assign open_count  = open_cnt_c;
    assign quota_pool  = pool;
    assign quota_avail = pool - held;   // 不变式 held <= pool,不会下溢
    assign sys_day     = sys_day_r;

    // ================= 柜台域:应答同步与结果锁存 =================
    always @(posedge clk_ctr or negedge rst_n) begin
        if (!rst_n) begin
            ack_c_s1 <= 1'b0; ack_c_s2 <= 1'b0; ack_c_s2d <= 1'b0;
            ctr_ack <= 1'b0; ctr_result <= 3'd0;
        end else begin
            ack_c_s1  <= ctr_ack_sys;
            ack_c_s2  <= ack_c_s1;
            ack_c_s2d <= ack_c_s2;
            ctr_ack   <= ack_c_s2;
            if (ack_c_s2 & ~ack_c_s2d)
                ctr_result <= ctr_result_sys;   // 结果在下一笔命令前保持稳定(MCP)
        end
    end

    // ================= 出餐机域:应答同步与结果锁存 =================
    always @(posedge clk_mach or negedge rst_n) begin
        if (!rst_n) begin
            ack_m_s1 <= 1'b0; ack_m_s2 <= 1'b0; ack_m_s2d <= 1'b0;
            mach_ack <= 1'b0; mach_result <= 3'd0;
        end else begin
            ack_m_s1  <= mach_ack_sys;
            ack_m_s2  <= ack_m_s1;
            ack_m_s2d <= ack_m_s2;
            mach_ack  <= ack_m_s2;
            if (ack_m_s2 & ~ack_m_s2d)
                mach_result <= mach_result_sys;
        end
    end

    // ================= 结算域:主时序 =================
    always @(posedge clk_sys or negedge rst_n) begin
        if (!rst_n) begin
            for (r = 0; r < MAX_PENDING; r = r + 1) begin
                s_valid[r] <= 1'b0; s_voucher[r] <= {VOUCHER_W{1'b0}};
                s_mp[r] <= {MP_W{1'b0}}; s_day[r] <= {DAY_W{1'b0}};
                s_limit[r] <= {QTY_W{1'b0}}; s_disp[r] <= {QTY_W{1'b0}};
                s_state[r] <= RC_OPEN; s_accepted[r] <= 1'b0;
                s_reason[r] <= RSN_NONE; s_pendup[r] <= 1'b0; s_age[r] <= 16'd0;
            end
            for (m = 0; m < N_MP; m = m + 1) begin
                bk_cur_auth[m] <= 16'd0; bk_cur_con[m] <= 16'd0; bk_cur_rel[m] <= 16'd0;
                bk_prev_auth[m] <= 16'd0; bk_prev_con[m] <= 16'd0; bk_prev_rel[m] <= 16'd0;
                mp_day_r[m] <= {{(DAY_W-1){1'b0}}, 1'b1};   // 营业日从 1 开始
            end
            pool <= {QUOTA_W{1'b0}}; rsv_open <= {QUOTA_W{1'b0}};
            cons_today <= {QUOTA_W{1'b0}}; sys_day_r <= {{(DAY_W-1){1'b0}}, 1'b1};
            ctr_cmd_pend <= 1'b0; mach_cmd_pend <= 1'b0;
            c_voucher <= {VOUCHER_W{1'b0}}; c_mp <= {MP_W{1'b0}}; c_limit <= {QTY_W{1'b0}};
            m_voucher <= {VOUCHER_W{1'b0}}; m_op <= 2'd0; m_qty <= {QTY_W{1'b0}};
            m_final <= 1'b0; m_soldout <= 1'b0;
            ctr_result_sys <= 3'd0; mach_result_sys <= 3'd0;
            ctr_ack_sys <= 1'b0; mach_ack_sys <= 1'b0;
            ctr_req_s1 <= 1'b0; ctr_req_s2 <= 1'b0; ctr_req_s2d <= 1'b0;
            mach_req_s1 <= 1'b0; mach_req_s2 <= 1'b0; mach_req_s2d <= 1'b0;
            tick_s1 <= 1'b0; tick_s2 <= 1'b0; tick_s2d <= 1'b0;
            close_s1 <= {N_MP{1'b0}}; close_s2 <= {N_MP{1'b0}}; close_s2d <= {N_MP{1'b0}};
            offl_s1 <= {N_MP{1'b0}}; offl_s2 <= {N_MP{1'b0}};
            query_valid <= 1'b0; query_status <= ST_NONE; query_dispensed <= {QTY_W{1'b0}};
            query_day <= {DAY_W{1'b0}}; query_mp <= {MP_W{1'b0}};
            query_reason <= RSN_NONE; query_pend_up <= 1'b0;
            recon_valid <= 1'b0; recon_mp <= {MP_W{1'b0}}; recon_day <= {DAY_W{1'b0}};
            recon_auth_cnt <= 16'd0; recon_consumed <= 16'd0; recon_released <= 16'd0;
        end else begin
            // ---- 1) 输入同步 ----
            ctr_req_s1 <= ctr_req;   ctr_req_s2 <= ctr_req_s1;   ctr_req_s2d <= ctr_req_s2;
            mach_req_s1 <= mach_req; mach_req_s2 <= mach_req_s1; mach_req_s2d <= mach_req_s2;
            tick_s1 <= sys_day_tick; tick_s2 <= tick_s1;         tick_s2d <= tick_s2;
            close_s1 <= mp_close;    close_s2 <= close_s1;       close_s2d <= close_s2;
            offl_s1 <= mp_offline;   offl_s2 <= offl_s1;

            // ---- 2) 命令捕获(同步后上升沿;数据在握手期间稳定,属 MCP) ----
            if (ctr_req_s2 & ~ctr_req_s2d) begin
                ctr_cmd_pend <= 1'b1;
                c_voucher <= ctr_voucher; c_mp <= ctr_mp; c_limit <= ctr_limit;
            end
            if (mach_req_s2 & ~mach_req_s2d) begin
                mach_cmd_pend <= 1'b1;
                m_voucher <= mach_voucher; m_op <= mach_op; m_qty <= mach_qty;
                m_final <= mach_final; m_soldout <= mach_soldout;
            end

            // ---- 3) 单拍脉冲的默认值 ----
            recon_valid <= 1'b0;
            query_valid <= 1'b0;

            // ---- 4) 承诺期限计时(与服务端午夜无关,只数 clk_sys 拍) ----
            for (r = 0; r < MAX_PENDING; r = r + 1)
                if (s_valid[r] && (s_state[r] == RC_OPEN) && (s_age[r] < TIMEOUT_C))
                    s_age[r] <= s_age[r] + 16'd1;

            // ---- 5) 额度批次:进入当日授予池,永不超过家庭日额度 ----
            if (batch_valid) begin
                if (batch_sum > {1'b0, FAMILY_QUOTA_C}) pool <= FAMILY_QUOTA_C;
                else                                    pool <= batch_sum[QUOTA_W-1:0];
            end

            // ---- 6) 服务端午夜:只结转,不改写任何券的营业日 ----
            if (tick_s2 & ~tick_s2d) begin
                pool       <= rsv_open;   // 承诺中的份额结转为新一日已授池
                cons_today <= {QUOTA_W{1'b0}};
                sys_day_r  <= sys_day_r + 1'b1;
            end

            // ---- 7) 餐点本地关店:营业日+1,账簿换代并发布上一日对账 ----
            for (m = 0; m < N_MP; m = m + 1) begin
                if (close_s2[m] & ~close_s2d[m]) begin
                    recon_valid    <= 1'b1;
                    recon_mp       <= m[MP_W-1:0];
                    recon_day      <= mp_day_r[m] - 1'b1;
                    recon_auth_cnt <= bk_prev_auth[m];
                    recon_consumed <= bk_prev_con[m];
                    recon_released <= bk_prev_rel[m];
                    bk_prev_auth[m] <= bk_cur_auth[m];
                    bk_prev_con[m]  <= bk_cur_con[m];
                    bk_prev_rel[m]  <= bk_cur_rel[m];
                    bk_cur_auth[m]  <= 16'd0;
                    bk_cur_con[m]   <= 16'd0;
                    bk_cur_rel[m]   <= 16'd0;
                    mp_day_r[m]     <= mp_day_r[m] + 1'b1;
                end
            end

            // ---- 8) 仲裁:每拍至多处理一笔记录事件 ----
            if (ctr_cmd_pend) begin
                // 柜台授券
                ctr_cmd_pend <= 1'b0;
                ctr_ack_sys  <= 1'b1;
                if ((c_limit == {QTY_W{1'b0}}) || (c_limit > MAX_QTY[QTY_W-1:0]) ||
                    (c_mp >= N_MP[MP_W-1:0])) begin
                    ctr_result_sys <= RES_INVALID;
                end else if (dup_found) begin
                    ctr_result_sys <= RES_DUPLICATE;   // 同券号重试,不重复出票
                end else if (auth_sum > pool_w) begin
                    ctr_result_sys <= RES_DEFER_QUOTA; // 额度不足,出票前暂缓
                end else if (!alloc_ok) begin
                    ctr_result_sys <= RES_DEFER_FULL;  // 待结记录已满
                end else begin
                    ctr_result_sys      <= RES_ISSUED;
                    s_valid[alloc_idx]  <= 1'b1;
                    s_voucher[alloc_idx]<= c_voucher;
                    s_mp[alloc_idx]     <= c_mp;
                    s_day[alloc_idx]    <= mp_day_r[c_mp]; // 授权时刻本地营业日
                    s_limit[alloc_idx]  <= c_limit;
                    s_disp[alloc_idx]   <= {QTY_W{1'b0}};
                    s_state[alloc_idx]  <= RC_OPEN;
                    s_accepted[alloc_idx] <= 1'b0;
                    s_reason[alloc_idx] <= RSN_NONE;
                    s_age[alloc_idx]    <= 16'd0;
                    s_pendup[alloc_idx] <= offl_s2[c_mp];  // 离线餐点先暂存
                    rsv_open            <= rsv_open + {{(QUOTA_W-QTY_W){1'b0}}, c_limit};
                    bk_cur_auth[c_mp]   <= bk_cur_auth[c_mp] + 16'd1;
                end
            end else if (mach_cmd_pend) begin
                // 出餐机事件
                mach_cmd_pend <= 1'b0;
                mach_ack_sys  <= 1'b1;
                if (!m_found) begin
                    mach_result_sys <= MRES_NOTFOUND;
                end else begin
                    case (m_op)
                    OP_ACCEPT: begin
                        if (s_state[m_idx] != RC_OPEN) begin
                            mach_result_sys <= MRES_CLOSED;
                        end else begin
                            // 重复接单幂等;接单不等于出餐
                            mach_result_sys <= s_accepted[m_idx] ? MRES_DUP_OK : MRES_OK;
                            s_accepted[m_idx] <= 1'b1;
                            if (offl_s2[s_mp[m_idx]]) s_pendup[m_idx] <= 1'b1;
                        end
                    end
                    OP_DISPENSE: begin
                        if (s_state[m_idx] != RC_OPEN) begin
                            mach_result_sys <= MRES_CLOSED;      // 终态补报
                        end else if (m_qty > s_limit[m_idx]) begin
                            mach_result_sys <= MRES_INVALID;     // 超过限额
                        end else if ((m_qty <= s_disp[m_idx]) && !m_final) begin
                            mach_result_sys <= MRES_DUP_OK;      // 同进度/更旧补报
                        end else begin
                            mach_result_sys <= MRES_OK;
                            s_disp[m_idx]     <= eff_qty;
                            s_accepted[m_idx] <= 1'b1;
                            cons_today <= cons_today + {{(QUOTA_W-QTY_W){1'b0}}, d_delta};
                            rsv_open   <= rsv_open - {{(QUOTA_W-QTY_W){1'b0}}, d_delta}
                                        - (d_finalize ? {{(QUOTA_W-QTY_W){1'b0}}, d_remain}
                                                      : {QUOTA_W{1'b0}});
                            // 按记录营业日记账:关门前授予的券仍记原营业日
                            if (s_day[m_idx] == mp_day_r[s_mp[m_idx]]) begin
                                bk_cur_con[s_mp[m_idx]] <= bk_cur_con[s_mp[m_idx]]
                                                         + {{(16-QTY_W){1'b0}}, d_delta};
                                if (d_finalize)
                                    bk_cur_rel[s_mp[m_idx]] <= bk_cur_rel[s_mp[m_idx]]
                                                             + {{(16-QTY_W){1'b0}}, d_remain};
                            end else begin
                                bk_prev_con[s_mp[m_idx]] <= bk_prev_con[s_mp[m_idx]]
                                                          + {{(16-QTY_W){1'b0}}, d_delta};
                                if (d_finalize)
                                    bk_prev_rel[s_mp[m_idx]] <= bk_prev_rel[s_mp[m_idx]]
                                                              + {{(16-QTY_W){1'b0}}, d_remain};
                            end
                            if (d_finalize) begin
                                if (eff_qty == s_limit[m_idx]) begin
                                    s_state[m_idx] <= RC_COMPLETED;      // 全部出餐
                                end else begin
                                    s_state[m_idx]  <= RC_RELEASED;       // 中断/售罄
                                    s_reason[m_idx] <= m_soldout ? RSN_SOLDOUT
                                                                 : RSN_REFUSED;
                                end
                            end
                            if (offl_s2[s_mp[m_idx]]) s_pendup[m_idx] <= 1'b1;
                        end
                    end
                    OP_REFUSE: begin
                        if (s_state[m_idx] != RC_OPEN) begin
                            mach_result_sys <= MRES_CLOSED;
                        end else begin
                            mach_result_sys <= MRES_OK;
                            s_state[m_idx]  <= RC_RELEASED;
                            s_reason[m_idx] <= m_soldout ? RSN_SOLDOUT : RSN_REFUSED;
                            rsv_open <= rsv_open
                                      - {{(QUOTA_W-QTY_W){1'b0}}, (s_limit[m_idx] - s_disp[m_idx])};
                            if (s_day[m_idx] == mp_day_r[s_mp[m_idx]])
                                bk_cur_rel[s_mp[m_idx]] <= bk_cur_rel[s_mp[m_idx]]
                                    + {{(16-QTY_W){1'b0}}, (s_limit[m_idx] - s_disp[m_idx])};
                            else
                                bk_prev_rel[s_mp[m_idx]] <= bk_prev_rel[s_mp[m_idx]]
                                    + {{(16-QTY_W){1'b0}}, (s_limit[m_idx] - s_disp[m_idx])};
                            if (offl_s2[s_mp[m_idx]]) s_pendup[m_idx] <= 1'b1;
                        end
                    end
                    default: mach_result_sys <= MRES_INVALID;
                    endcase
                end
            end else if (to_found) begin
                // 超时撤销:承诺期限内未结清,归还剩余额度
                s_state[to_idx]  <= RC_RELEASED;
                s_reason[to_idx] <= RSN_TIMEOUT;
                rsv_open <= rsv_open
                          - {{(QUOTA_W-QTY_W){1'b0}}, (s_limit[to_idx] - s_disp[to_idx])};
                if (s_day[to_idx] == mp_day_r[s_mp[to_idx]])
                    bk_cur_rel[s_mp[to_idx]] <= bk_cur_rel[s_mp[to_idx]]
                        + {{(16-QTY_W){1'b0}}, (s_limit[to_idx] - s_disp[to_idx])};
                else
                    bk_prev_rel[s_mp[to_idx]] <= bk_prev_rel[s_mp[to_idx]]
                        + {{(16-QTY_W){1'b0}}, (s_limit[to_idx] - s_disp[to_idx])};
                if (offl_s2[s_mp[to_idx]]) s_pendup[to_idx] <= 1'b1;
            end else if (up_found) begin
                // 联网恢复后逐笔补传;终态记录补传后即可被回收
                s_pendup[up_idx] <= 1'b0;
            end

            // ---- 9) 握手回落 ----
            if (!ctr_req_s2)  ctr_ack_sys  <= 1'b0;
            if (!mach_req_s2) mach_ack_sys <= 1'b0;

            // ---- 10) 骑手查询 ----
            if (query_req) begin
                query_valid <= 1'b1;
                if (q_found) begin
                    query_status <= (s_state[q_idx] == RC_COMPLETED) ? ST_COMPLETED :
                                    (s_state[q_idx] == RC_RELEASED)  ? ST_RELEASED  :
                                    (s_disp[q_idx] != {QTY_W{1'b0}}) ? ST_DISPENSED :
                                    s_accepted[q_idx]                ? ST_ACCEPTED  :
                                                                       ST_AUTHORIZED;
                    query_dispensed <= s_disp[q_idx];
                    query_day       <= s_day[q_idx];
                    query_mp        <= s_mp[q_idx];
                    query_reason    <= s_reason[q_idx];
                    query_pend_up   <= s_pendup[q_idx];
                end else begin
                    query_status    <= ST_NONE;
                    query_dispensed <= {QTY_W{1'b0}};
                    query_day       <= {DAY_W{1'b0}};
                    query_mp        <= {MP_W{1'b0}};
                    query_reason    <= RSN_NONE;
                    query_pend_up   <= 1'b0;
                end
            end
        end
    end

endmodule
`default_nettype wire
