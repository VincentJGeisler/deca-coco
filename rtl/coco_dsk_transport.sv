////////////////////////////////////////////////////////////////////////////////
// DECA host-backed DSK block transport (protocol v1)
//
// Bridges the MiSTer SD block slave interface (sd_lba / sd_rd / sd_ack /
// sd_buff_*) and image mount signals (img_mounted / img_readonly / img_size)
// to a framed, CRC-8 protected byte stream from the host PC.
//
// Frame format (little-endian):
//   [0]    0xD5 magic
//   [1]    0x01 version
//   [2]    message type
//   [3]    drive (0)
//   [4:5]  payload length N
//   [6..]  payload (N bytes)
//   [last] CRC-8/SMBUS (poly 0x07, init 0x00) over bytes [1 .. 6+N-1]
////////////////////////////////////////////////////////////////////////////////

module coco_dsk_transport #(
    parameter integer CLOCK_HZ = 50_000_000,
    parameter integer RESP_TIMEOUT_CYCLES = CLOCK_HZ / 10,
    parameter [31:0] SUPPORTED_SIZE = 32'd161280
) (
    input  wire        clk,
    input  wire        reset_n,

    // Host byte stream
    input  wire        rx_valid,
    input  wire [7:0]  rx_data,
    output wire        rx_ready,
    output reg         tx_valid,
    output reg  [7:0]  tx_data,
    input  wire        tx_ready,

    // MiSTer image mount outputs (to coco_fdc)
    output reg         img_mounted,
    output reg         img_readonly,
    output reg  [63:0] img_size,

    // MiSTer SD block slave interface (from coco_fdc)
    input  wire [31:0] sd_lba,
    input  wire [5:0]  sd_blk_cnt,
    input  wire        sd_rd,
    input  wire        sd_wr,
    output reg         sd_ack,
    output reg  [8:0]  sd_buff_addr,
    output reg  [7:0]  sd_buff_dout,
    input  wire [7:0]  sd_buff_din,
    output reg         sd_buff_wr,
    output reg  [1:0]  sd_error,

    // Diagnostics
    output reg  [15:0] bad_crc_count,
    output wire        mounted_ready,
    output wire        host_link_active
);

    localparam [7:0] MAGIC   = 8'hD5;
    localparam [7:0] VERSION = 8'h01;

    localparam [7:0] MSG_HELLO      = 8'h01;
    localparam [7:0] MSG_PING       = 8'h02;
    localparam [7:0] MSG_MOUNT      = 8'h10;
    localparam [7:0] MSG_EJECT      = 8'h11;
    localparam [7:0] MSG_MOUNT_ACK  = 8'h12;
    localparam [7:0] MSG_READ_REQ   = 8'h20;
    localparam [7:0] MSG_SECTOR_DATA = 8'h21;
    localparam [7:0] MSG_NACK       = 8'h22;
    localparam [7:0] MSG_ERROR      = 8'h7F;

    localparam [7:0] GEOMETRY_COCO_35T_SS_18X256 = 8'h01;
    localparam [7:0] FLAG_READONLY = 8'h01;

    localparam [7:0] ERR_BAD_FRAME = 8'h01;
    localparam [7:0] ERR_UNSUPPORTED_GEOMETRY = 8'h02;
    localparam [7:0] ERR_OUT_OF_RANGE = 8'h03;

    localparam [15:0] MAX_FRAME_PAYLOAD = 16'd520;

    function automatic [7:0] crc8_byte(input [7:0] crc_in, input [7:0] data);
        reg [7:0] c;
        integer i;
        begin
            c = crc_in ^ data;
            for (i = 0; i < 8; i = i + 1)
                c = c[7] ? ((c << 1) ^ 8'h07) : (c << 1);
            crc8_byte = c;
        end
    endfunction

    // Frame buffer: 1024 x 8 (one M9K block)
    reg [7:0] frame_buf [0:1023];
    reg       fb_we;
    reg [9:0] fb_waddr;
    reg [7:0] fb_wdata;
    reg [9:0] fb_raddr;
    reg [7:0] frame_buf_q;

    always @(posedge clk) begin
        if (fb_we)
            frame_buf[fb_waddr] <= fb_wdata;
        frame_buf_q <= frame_buf[fb_raddr];
    end

    // RX frame parser
    typedef enum logic [2:0] {
        RX_IDLE,
        RX_HDR,
        RX_BODY,
        RX_DISPATCH
    } rx_state_t;

    rx_state_t rx_state;
    reg [2:0]  hdr_idx;
    reg [7:0]  rx_type, rx_drive;
    reg [15:0] pay_len, pay_idx;
    reg [7:0]  rx_crc;
    reg [7:0]  p0, p1, p2, p3, p4, p5;
    reg [15:0] link_watchdog;

    assign rx_ready = (rx_state != RX_DISPATCH);
    assign host_link_active = (link_watchdog != 16'hFFFF);

    // Mounted image state
    reg        ready_reg;
    reg [7:0]  req_seq;

    assign mounted_ready = ready_reg;

    // TX ring buffer and push FSM
    reg [7:0] tx_fifo [0:63];
    reg [5:0] tx_wptr, tx_rptr;
    reg [6:0] tx_count;

    reg        hello_pending, mount_ack_pending, read_req_pending, error_pending;
    reg [7:0]  mount_ack_status, mount_ack_ready, mount_ack_wp;
    reg [31:0] read_req_lba;
    reg [7:0]  read_req_seq;
    reg [7:0]  error_code_reg, error_detail_reg;

    typedef enum logic [1:0] {
        PUSH_IDLE,
        PUSH_SEND
    } push_state_t;

    push_state_t push_state;
    reg [7:0]  push_type;
    reg [15:0] push_len;
    reg [9:0]  push_idx;
    reg [7:0]  push_crc;
    reg        tx_push_we;
    reg [7:0]  tx_push_data;

    reg [7:0] push_byte;
    wire [2:0] payload_idx = push_idx[2:0] - 3'd6;
    always @* begin
        case (push_idx)
            0: push_byte = MAGIC;
            1: push_byte = VERSION;
            2: push_byte = push_type;
            3: push_byte = 8'h00;
            4: push_byte = push_len[7:0];
            5: push_byte = push_len[15:8];
            default: begin
                case (push_type)
                    MSG_HELLO: begin
                        case (payload_idx)
                            0: push_byte = SUPPORTED_SIZE[7:0];
                            1: push_byte = SUPPORTED_SIZE[15:8];
                            2: push_byte = SUPPORTED_SIZE[23:16];
                            3: push_byte = SUPPORTED_SIZE[31:24];
                            4: push_byte = 8'd0;
                            5: push_byte = 8'd2;
                            6: push_byte = 8'h01;
                            default: push_byte = 8'h00;
                        endcase
                    end
                    MSG_MOUNT_ACK: begin
                        case (payload_idx)
                            0: push_byte = mount_ack_status;
                            1: push_byte = mount_ack_ready;
                            default: push_byte = mount_ack_wp;
                        endcase
                    end
                    MSG_READ_REQ: begin
                        case (payload_idx)
                            0: push_byte = read_req_lba[7:0];
                            1: push_byte = read_req_lba[15:8];
                            2: push_byte = read_req_lba[23:16];
                            3: push_byte = read_req_lba[31:24];
                            4: push_byte = 8'd0;
                            default: push_byte = read_req_seq;
                        endcase
                    end
                    default: begin
                        if (push_idx == 10'd6)
                            push_byte = error_code_reg;
                        else
                            push_byte = error_detail_reg;
                    end
                endcase
            end
        endcase
    end

    // Block transfer FSM
    typedef enum logic [2:0] {
        BLK_IDLE,
        BLK_WAIT,
        BLK_PRIME,
        BLK_PRIME2,
        BLK_RUN,
        BLK_TAIL,
        BLK_NACK,
        BLK_DRAIN
    } blk_state_t;

    blk_state_t blk_state;
    reg [31:0] active_lba;
    reg [7:0]  active_seq;
    reg [8:0]  stream_idx;
    reg [5:0]  drain_timer;
    reg [31:0] resp_timer;
    wire [31:0] mount_frame_size = {p3, p2, p1, p0};
    wire        mount_valid = (rx_drive == 8'd0) &&
                              (mount_frame_size == SUPPORTED_SIZE) &&
                              (p4 == GEOMETRY_COCO_35T_SS_18X256) &&
                              (p5[0] == FLAG_READONLY);
    wire        sector_match = (blk_state == BLK_WAIT) && (rx_drive == 8'd0) &&
                               (pay_len == 16'd517) &&
                               ({p3, p2, p1, p0} == active_lba) &&
                               (p4 == active_seq);
    wire        nack_match = (blk_state == BLK_WAIT) && (rx_drive == 8'd0) &&
                             (pay_len >= 16'd2) && (p0 == active_seq);
    wire        rx_abort_blk = (rx_state == RX_DISPATCH) &&
                               ((rx_type == MSG_EJECT) || (rx_type == MSG_MOUNT));

    wire fb_busy = (blk_state == BLK_PRIME) || (blk_state == BLK_PRIME2) ||
                   (blk_state == BLK_RUN) || (blk_state == BLK_TAIL);
    wire tx_pop = (!tx_valid || tx_ready) && (tx_count != 0);

    always @(posedge clk) begin
        if (!reset_n) begin
            rx_state <= RX_IDLE;
            hdr_idx <= 3'd0;
            rx_type <= 8'd0;
            rx_drive <= 8'd0;
            pay_len <= 16'd0;
            pay_idx <= 16'd0;
            rx_crc <= 8'd0;
            {p0, p1, p2, p3, p4, p5} <= 48'd0;
            fb_we <= 1'b0;
            fb_waddr <= 10'd0;
            fb_wdata <= 8'd0;
            fb_raddr <= 10'd0;
            bad_crc_count <= 16'd0;
            link_watchdog <= 16'hFFFF;

            ready_reg <= 1'b0;
            img_mounted <= 1'b0;
            img_readonly <= 1'b1;
            img_size <= 64'd0;
            req_seq <= 8'd0;

            blk_state <= BLK_IDLE;
            active_lba <= 32'd0;
            active_seq <= 8'd0;
            stream_idx <= 9'd0;
            drain_timer <= 6'd0;
            resp_timer <= 32'd0;
            sd_ack <= 1'b0;
            sd_buff_addr <= 9'd0;
            sd_buff_dout <= 8'd0;
            sd_buff_wr <= 1'b0;
            sd_error <= 2'b00;

            tx_wptr <= 6'd0;
            tx_rptr <= 6'd0;
            tx_count <= 7'd0;
            tx_valid <= 1'b0;
            tx_data <= 8'd0;
            push_state <= PUSH_IDLE;
            push_type <= 8'd0;
            push_len <= 10'd0;
            push_idx <= 10'd0;
            push_crc <= 8'd0;
            tx_push_we <= 1'b0;
            tx_push_data <= 8'd0;

            hello_pending <= 1'b1;
            mount_ack_pending <= 1'b0;
            read_req_pending <= 1'b0;
            error_pending <= 1'b0;
            mount_ack_status <= 8'd0;
            mount_ack_ready <= 8'd0;
            mount_ack_wp <= 8'd1;
            read_req_lba <= 32'd0;
            read_req_seq <= 8'd0;
            error_code_reg <= 8'd0;
            error_detail_reg <= 8'd0;
        end else begin
            img_mounted <= 1'b0;
            fb_we <= 1'b0;
            tx_push_we <= 1'b0;
            if (link_watchdog != 16'hFFFF)
                link_watchdog <= link_watchdog + 1'b1;

            // ---------------- RX parser ----------------
            // Dispatch on the cycle after the CRC byte, independent of rx_valid.
            if (rx_state == RX_DISPATCH) begin
                rx_state <= RX_IDLE;
                case (rx_type)
                    MSG_PING: hello_pending <= 1'b1;

                    MSG_MOUNT: begin
                        req_seq <= req_seq + 1'b1;
                        blk_state <= BLK_IDLE;
                        sd_ack <= 1'b0;
                        sd_buff_wr <= 1'b0;
                        sd_error <= 2'b00;
                        img_mounted <= 1'b1;
                        img_readonly <= 1'b1;
                        mount_ack_pending <= 1'b1;
                        mount_ack_wp <= 8'd1;
                        if (mount_valid) begin
                            ready_reg <= 1'b1;
                            img_size <= {32'd0, SUPPORTED_SIZE};
                            mount_ack_status <= 8'd0;
                            mount_ack_ready <= 8'd1;
                        end else begin
                            ready_reg <= 1'b0;
                            img_size <= 64'd0;
                            mount_ack_status <= ERR_UNSUPPORTED_GEOMETRY;
                            mount_ack_ready <= 8'd0;
                            error_code_reg <= ERR_UNSUPPORTED_GEOMETRY;
                            error_detail_reg <= p4;
                            error_pending <= 1'b1;
                        end
                    end

                    MSG_EJECT: begin
                        ready_reg <= 1'b0;
                        img_size <= 64'd0;
                        img_readonly <= 1'b1;
                        img_mounted <= 1'b1;
                        req_seq <= req_seq + 1'b1;
                        blk_state <= BLK_IDLE;
                        sd_ack <= 1'b0;
                        sd_buff_wr <= 1'b0;
                        sd_error <= 2'b00;
                        mount_ack_pending <= 1'b1;
                        mount_ack_status <= 8'd0;
                        mount_ack_ready <= 8'd0;
                        mount_ack_wp <= 8'd1;
                    end

                    MSG_SECTOR_DATA: begin
                        if (sector_match)
                            blk_state <= BLK_PRIME;
                    end

                    MSG_NACK: begin
                        if (nack_match) begin
                            sd_error <= (p1 == ERR_OUT_OF_RANGE) ? 2'b10 : 2'b01;
                            sd_buff_wr <= 1'b0;
                            sd_ack <= 1'b1;
                            blk_state <= BLK_NACK;
                        end
                    end

                    default: ;
                endcase
            end else if (rx_valid) begin
                link_watchdog <= 16'd0;
                case (rx_state)
                    RX_IDLE: begin
                        if (rx_data == MAGIC) begin
                            rx_state <= RX_HDR;
                            hdr_idx <= 3'd0;
                            rx_crc <= 8'd0;
                        end
                    end

                    RX_HDR: begin
                        rx_crc <= crc8_byte(rx_crc, rx_data);
                        case (hdr_idx)
                            0: begin
                                if (rx_data != VERSION) begin
                                    error_code_reg <= ERR_BAD_FRAME;
                                    error_detail_reg <= 8'h01;
                                    error_pending <= 1'b1;
                                    rx_state <= RX_IDLE;
                                end else begin
                                    hdr_idx <= 3'd1;
                                end
                            end
                            1: begin
                                rx_type <= rx_data;
                                hdr_idx <= 3'd2;
                            end
                            2: begin
                                rx_drive <= rx_data;
                                hdr_idx <= 3'd3;
                            end
                            3: begin
                                pay_len[7:0] <= rx_data;
                                hdr_idx <= 3'd4;
                            end
                            default: begin
                                pay_len[15:8] <= rx_data;
                                if ({rx_data, pay_len[7:0]} > MAX_FRAME_PAYLOAD) begin
                                    error_code_reg <= ERR_BAD_FRAME;
                                    error_detail_reg <= 8'h02;
                                    error_pending <= 1'b1;
                                    rx_state <= RX_IDLE;
                                end else begin
                                    pay_idx <= 16'd0;
                                    rx_state <= RX_BODY;
                                end
                            end
                        endcase
                    end

                    RX_BODY: begin
                        if (pay_idx < pay_len) begin
                            fb_we <= !fb_busy;
                            fb_waddr <= pay_idx[9:0];
                            fb_wdata <= rx_data;
                            rx_crc <= crc8_byte(rx_crc, rx_data);
                            if (pay_idx < 16'd6) begin
                                case (pay_idx[2:0])
                                    3'd0: p0 <= rx_data;
                                    3'd1: p1 <= rx_data;
                                    3'd2: p2 <= rx_data;
                                    3'd3: p3 <= rx_data;
                                    3'd4: p4 <= rx_data;
                                    default: p5 <= rx_data;
                                endcase
                            end
                            pay_idx <= pay_idx + 1'b1;
                        end else begin
                            if (rx_data == rx_crc) begin
                                rx_state <= RX_DISPATCH;
                            end else begin
                                bad_crc_count <= bad_crc_count + 1'b1;
                                error_code_reg <= ERR_BAD_FRAME;
                                error_detail_reg <= 8'h03;
                                error_pending <= 1'b1;
                                rx_state <= RX_IDLE;
                            end
                        end
                    end

                    default: rx_state <= RX_IDLE;
                endcase
            end

            // ---------------- Block streamer ----------------
            // wd1793 shifts sd_ack on ce and needs 5 ce highs to drop sd_rd/sd_wr
            // and 5 ce lows to drop sd_busy, then samples sd_error on the next ce.
            if (rx_abort_blk) begin
                blk_state <= BLK_IDLE;
                sd_ack <= 1'b0;
                sd_buff_wr <= 1'b0;
                sd_error <= 2'b00;
                read_req_pending <= 1'b0;
            end else begin
                case (blk_state)
                    BLK_IDLE: begin
                        sd_ack <= 1'b0;
                        sd_buff_wr <= 1'b0;
                        if (sd_wr) begin
                            sd_error <= 2'b01;
                            sd_ack <= 1'b1;
                            blk_state <= BLK_NACK;
                        end else if (sd_rd) begin
                            if (!ready_reg) begin
                                sd_error <= 2'b10;
                                sd_ack <= 1'b1;
                                blk_state <= BLK_NACK;
                            end else begin
                                sd_error <= 2'b00;
                                active_lba <= sd_lba;
                                active_seq <= req_seq;
                                req_seq <= req_seq + 1'b1;
                                read_req_lba <= sd_lba;
                                read_req_seq <= req_seq;
                                read_req_pending <= 1'b1;
                                resp_timer <= 32'd0;
                                blk_state <= BLK_WAIT;
                            end
                        end
                    end

                    BLK_WAIT: begin
                        if (!ready_reg) begin
                            blk_state <= BLK_IDLE;
                            sd_ack <= 1'b0;
                            sd_buff_wr <= 1'b0;
                        end else if (resp_timer >= RESP_TIMEOUT_CYCLES - 1) begin
                            sd_error <= 2'b01;
                            sd_ack <= 1'b1;
                            blk_state <= BLK_NACK;
                        end else begin
                            resp_timer <= resp_timer + 1'b1;
                        end
                    end

                    BLK_PRIME: begin
                        if (!ready_reg)
                            blk_state <= BLK_IDLE;
                        else begin
                            fb_raddr <= 10'd5;
                            blk_state <= BLK_PRIME2;
                        end
                    end

                    BLK_PRIME2: begin
                        if (!ready_reg)
                            blk_state <= BLK_IDLE;
                        else begin
                            fb_raddr <= 10'd6;
                            stream_idx <= 9'd0;
                            blk_state <= BLK_RUN;
                        end
                    end

                    BLK_RUN: begin
                        if (!ready_reg) begin
                            blk_state <= BLK_IDLE;
                            sd_ack <= 1'b0;
                            sd_buff_wr <= 1'b0;
                        end else begin
                            sd_buff_addr <= stream_idx;
                            sd_buff_dout <= frame_buf_q;
                            sd_buff_wr <= 1'b1;
                            sd_ack <= 1'b1;
                            fb_raddr <= 10'd7 + {1'b0, stream_idx};
                            stream_idx <= stream_idx + 1'b1;
                            if (stream_idx == 9'd511)
                                blk_state <= BLK_TAIL;
                        end
                    end

                    BLK_TAIL: begin
                        sd_buff_wr <= 1'b0;
                        sd_ack <= 1'b0;
                        blk_state <= BLK_IDLE;
                    end

                    BLK_NACK: begin
                        sd_buff_wr <= 1'b0;
                        if (!sd_rd && !sd_wr) begin
                            sd_ack <= 1'b0;
                            drain_timer <= 6'd47;
                            blk_state <= BLK_DRAIN;
                        end
                    end

                    BLK_DRAIN: begin
                        sd_buff_wr <= 1'b0;
                        if (drain_timer != 6'd0)
                            drain_timer <= drain_timer - 1'b1;
                        else
                            blk_state <= BLK_IDLE;
                    end

                    default: blk_state <= BLK_IDLE;
                endcase
            end

            // ---------------- TX frame push ----------------
            case (push_state)
                PUSH_IDLE: begin
                    if ((64 - tx_count) >= 16) begin
                        if (hello_pending) begin
                            hello_pending <= 1'b0;
                            push_type <= MSG_HELLO;
                            push_len <= 10'd8;
                            push_idx <= 10'd0;
                            push_crc <= 8'd0;
                            push_state <= PUSH_SEND;
                        end else if (mount_ack_pending) begin
                            mount_ack_pending <= 1'b0;
                            push_type <= MSG_MOUNT_ACK;
                            push_len <= 10'd3;
                            push_idx <= 10'd0;
                            push_crc <= 8'd0;
                            push_state <= PUSH_SEND;
                        end else if (read_req_pending) begin
                            read_req_pending <= 1'b0;
                            push_type <= MSG_READ_REQ;
                            push_len <= 10'd6;
                            push_idx <= 10'd0;
                            push_crc <= 8'd0;
                            push_state <= PUSH_SEND;
                        end else if (error_pending) begin
                            error_pending <= 1'b0;
                            push_type <= MSG_ERROR;
                            push_len <= 10'd2;
                            push_idx <= 10'd0;
                            push_crc <= 8'd0;
                            push_state <= PUSH_SEND;
                        end
                    end
                end

                PUSH_SEND: begin
                    tx_push_we <= 1'b1;
                    if (push_idx == (10'd6 + push_len)) begin
                        tx_push_data <= push_crc;
                        push_state <= PUSH_IDLE;
                    end else begin
                        tx_push_data <= push_byte;
                        if (push_idx >= 10'd1 && push_idx <= (10'd5 + push_len))
                            push_crc <= crc8_byte(push_crc, push_byte);
                        push_idx <= push_idx + 1'b1;
                    end
                end

                default: push_state <= PUSH_IDLE;
            endcase

            if (tx_push_we) begin
                tx_fifo[tx_wptr] <= tx_push_data;
                tx_wptr <= tx_wptr + 1'b1;
            end

            if (!tx_valid || tx_ready) begin
                if (tx_count != 0) begin
                    tx_data <= tx_fifo[tx_rptr];
                    tx_valid <= 1'b1;
                    tx_rptr <= tx_rptr + 1'b1;
                end else begin
                    tx_valid <= 1'b0;
                end
            end

            case ({tx_push_we, tx_pop})
                2'b10: tx_count <= tx_count + 1'b1;
                2'b01: tx_count <= tx_count - 1'b1;
                default: tx_count <= tx_count;
            endcase
        end
    end

endmodule
