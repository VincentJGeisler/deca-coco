////////////////////////////////////////////////////////////////////////////////
// DECA host-backed CAS intake transport (protocol v1, selectable host JTAG UART).
//
// Shares the DSK v1 framing so host tools use identical CRC-8/SMBUS framing:
//   [0]    0xCA magic (CAS; DSK uses 0xD5)
//   [1]    0x01 version
//   [2]    message type
//   [3]    unit (0)
//   [4:5]  payload length N (little-endian, 0..261)
//   [6..]  payload (N bytes)
//   [last] CRC-8/SMBUS (poly 0x07, init 0x00) over bytes [1 .. 6+N-1]
//
// Messages (host -> FPGA):
//   0x01 HELLO       -> replies HELLO
//   0x02 PING        -> replies PING
//   0x10 MOUNT       -> <I B B name...> size, flags (bit0: rewind on completion), name_len, name
//   0x11 EJECT       -> unmounts image and resets playback position/EOI
//   0x13 CAS_DATA    -> <I B data...> stream offset, chunk length (1..256; 0 means 256), bytes
//   0x14 REWIND      -> explicit host rewind to byte 0 of the mounted image
//   0x15 STATUS_REQ  -> replies STATUS
//
// Messages (FPGA -> host):
//   0x01 HELLO       -> <I H> max image bytes, protocol flags (bit0: rewind/status supported)
//   0x02 PING        -> empty
//   0x12 MOUNT_ACK   -> <B B I> status (0 ok, 1 oversize, 2 zero length, 3 bad state), mounted, size
//   0x16 STATUS      -> <B I I> flags (b0 mounted, b1 busy, b2 error, b3 playing,
//                       b4 underrun, b5 eoi, b6 motor_on), image_size, byte_position
//   0x22 NACK        -> <B B I> error code, detail, expected stream offset
//   0x7F ERROR       -> <B B> error code, detail
////////////////////////////////////////////////////////////////////////////////

module coco_cas_transport #(
    parameter integer ADDRESS_WIDTH = 16,
    parameter integer MAX_IMAGE_BYTES = 8192
) (
    input  wire                     clk,
    input  wire                     reset_n,

    input  wire                     rx_valid,
    input  wire [7:0]               rx_data,
    output wire                     rx_ready,
    output reg                      tx_valid,
    output reg  [7:0]               tx_data,
    input  wire                     tx_ready,

    output reg                      eject,
    output reg                      intake_start,
    output reg  [ADDRESS_WIDTH:0]   intake_size,
    output wire                     intake_valid,
    output wire [7:0]               intake_data,
    input  wire                     intake_ready,
    input  wire                     intake_done,
    input  wire                     intake_busy,
    input  wire                     intake_error,
    input  wire                     mounted,
    input  wire [ADDRESS_WIDTH:0]   image_size,

    output reg                      rewind,
    input  wire                     motor_on,
    input  wire                     playing,
    input  wire                     underrun,
    input  wire                     end_of_image,
    input  wire [ADDRESS_WIDTH:0]   byte_position,

    output reg  [15:0]              bad_crc_count
);

    localparam [7:0] MAGIC   = 8'hCA;
    localparam [7:0] VERSION = 8'h01;

    localparam [7:0] MSG_HELLO      = 8'h01;
    localparam [7:0] MSG_PING       = 8'h02;
    localparam [7:0] MSG_MOUNT      = 8'h10;
    localparam [7:0] MSG_EJECT      = 8'h11;
    localparam [7:0] MSG_MOUNT_ACK  = 8'h12;
    localparam [7:0] MSG_CAS_DATA   = 8'h13;
    localparam [7:0] MSG_REWIND     = 8'h14;
    localparam [7:0] MSG_STATUS_REQ = 8'h15;
    localparam [7:0] MSG_STATUS     = 8'h16;
    localparam [7:0] MSG_NACK       = 8'h22;
    localparam [7:0] MSG_ERROR      = 8'h7F;

    localparam [7:0] ERR_BAD_FRAME  = 8'h01;
    localparam [7:0] ERR_BAD_STATE  = 8'h02;
    localparam [7:0] ERR_OFFSET     = 8'h03;

    localparam integer MAX_PAYLOAD = 261; // 4B offset + 1B len + 256B data
    localparam [15:0] MAX_PAYLOAD_16 = 16'(MAX_PAYLOAD);
    localparam [31:0] MAX_IMAGE_32 = 32'(MAX_IMAGE_BYTES);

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

    // One verified data chunk (up to 256 bytes) before committing to the image store.
    reg [7:0] chunk_buf [0:255];
    reg [7:0] tx_buf [0:8];

    typedef enum logic [2:0] {
        RX_MAGIC,
        RX_HDR,
        RX_BODY,
        RX_CRC,
        RX_CHUNK_SEND,
        RX_WAIT_DONE
    } rx_state_t;

    rx_state_t rx_state;
    reg [2:0]  hdr_idx;
    reg [7:0]  rx_type;
    reg [15:0] pay_len;
    reg [15:0] body_idx;
    reg [7:0]  rx_crc;

    reg [31:0] mount_size;
    reg        mount_rewind;
    reg        receiving;
    reg [31:0] write_offset;

    reg [31:0] data_offset;
    reg [8:0]  chunk_len;
    reg [8:0]  chunk_idx;
    reg [7:0]  chunk_q;

    assign rx_ready = (rx_state == RX_CHUNK_SEND || rx_state == RX_WAIT_DONE) ? 1'b0 : 1'b1;
    wire rx_accept = rx_valid && rx_ready;

    assign intake_valid = (rx_state == RX_CHUNK_SEND);
    assign intake_data = chunk_q;

    // TX serializer
    typedef enum logic [1:0] {
        TX_IDLE,
        TX_HDR,
        TX_BODY,
        TX_CRC
    } tx_state_t;

    tx_state_t tx_state;
    reg        tx_req;
    reg [7:0]  tx_type;
    reg [4:0]  tx_len;
    reg        tx_busy;
    reg [7:0]  tx_type_latched;
    reg [4:0]  tx_len_latched;
    reg [4:0]  tx_idx;
    reg [2:0]  tx_hdr_idx;
    reg [7:0]  tx_crc;

    wire tx_idle = (tx_state == TX_IDLE) && !tx_req;
    wire [31:0] chunk_end_offset = data_offset + {23'd0, chunk_len};

    task automatic queue_ack(input [7:0] status, input bit is_mounted, input [31:0] size);
        begin
            tx_buf[0] <= status;
            tx_buf[1] <= {7'd0, is_mounted};
            tx_buf[2] <= size[7:0];
            tx_buf[3] <= size[15:8];
            tx_buf[4] <= size[23:16];
            tx_buf[5] <= size[31:24];
            tx_type <= MSG_MOUNT_ACK;
            tx_len <= 5'd6;
            tx_req <= 1'b1;
        end
    endtask

    task automatic queue_nack(input [7:0] code, input [7:0] detail, input [31:0] expected);
        begin
            tx_buf[0] <= code;
            tx_buf[1] <= detail;
            tx_buf[2] <= expected[7:0];
            tx_buf[3] <= expected[15:8];
            tx_buf[4] <= expected[23:16];
            tx_buf[5] <= expected[31:24];
            tx_type <= MSG_NACK;
            tx_len <= 5'd6;
            tx_req <= 1'b1;
        end
    endtask

    wire [31:0] image_size_32 = 32'(image_size);
    wire [31:0] byte_position_32 = 32'(byte_position);

    task automatic queue_status;
        begin
            tx_buf[0] <= {1'b0, motor_on, end_of_image, underrun, playing, intake_error, intake_busy, mounted};
            tx_buf[1] <= image_size_32[7:0];
            tx_buf[2] <= image_size_32[15:8];
            tx_buf[3] <= image_size_32[23:16];
            tx_buf[4] <= image_size_32[31:24];
            tx_buf[5] <= byte_position_32[7:0];
            tx_buf[6] <= byte_position_32[15:8];
            tx_buf[7] <= byte_position_32[23:16];
            tx_buf[8] <= byte_position_32[31:24];
            tx_type <= MSG_STATUS;
            tx_len <= 5'd9;
            tx_req <= 1'b1;
        end
    endtask

    task automatic dispatch_frame;
        begin
            case (rx_type)
                MSG_HELLO: begin
                    tx_buf[0] <= MAX_IMAGE_32[7:0];
                    tx_buf[1] <= MAX_IMAGE_32[15:8];
                    tx_buf[2] <= MAX_IMAGE_32[23:16];
                    tx_buf[3] <= MAX_IMAGE_32[31:24];
                    tx_buf[4] <= 8'h01;
                    tx_buf[5] <= 8'h00;
                    tx_type <= MSG_HELLO;
                    tx_len <= 5'd6;
                    tx_req <= 1'b1;
                end
                MSG_PING: begin
                    tx_type <= MSG_PING;
                    tx_len <= 5'd0;
                    tx_req <= 1'b1;
                end
                MSG_MOUNT: begin
                    if (pay_len < 16'd6 || pay_len < (16'd6 + {8'd0, chunk_buf[1]})) begin
                        queue_ack(8'd3, 1'b0, 32'd0);
                    end else if (mount_size == 32'd0) begin
                        receiving <= 1'b0;
                        queue_ack(8'd2, 1'b0, mount_size);
                    end else if (mount_size > MAX_IMAGE_32) begin
                        receiving <= 1'b0;
                        queue_ack(8'd1, 1'b0, mount_size);
                    end else begin
                        intake_start <= 1'b1;
                        intake_size <= mount_size[ADDRESS_WIDTH:0];
                        mount_rewind <= chunk_buf[0][0];
                        write_offset <= 32'd0;
                        receiving <= 1'b1;
                        queue_ack(8'd0, 1'b0, mount_size);
                    end
                end
                MSG_EJECT: begin
                    eject <= 1'b1;
                    receiving <= 1'b0;
                    write_offset <= 32'd0;
                    queue_ack(8'd0, 1'b0, 32'd0);
                end
                MSG_CAS_DATA: begin
                    if (!receiving || intake_error) begin
                        queue_nack(ERR_BAD_STATE, 8'h00, write_offset);
                    end else if (chunk_len == 0 || data_offset != write_offset || chunk_end_offset > mount_size) begin
                        queue_nack(ERR_OFFSET, 8'h00, write_offset);
                    end else begin
                        chunk_q <= chunk_buf[0];
                        chunk_idx <= 9'd1;
                        rx_state <= RX_CHUNK_SEND;
                    end
                end
                MSG_REWIND: begin
                    rewind <= 1'b1;
                    queue_status();
                end
                MSG_STATUS_REQ: begin
                    queue_status();
                end
                default: begin
                    tx_buf[0] <= ERR_BAD_FRAME;
                    tx_buf[1] <= rx_type;
                    tx_type <= MSG_ERROR;
                    tx_len <= 5'd2;
                    tx_req <= 1'b1;
                end
            endcase
        end
    endtask

    always @(posedge clk) begin
        if (!reset_n) begin
            rx_state <= RX_MAGIC;
            hdr_idx <= 3'd0;
            rx_type <= 8'd0;
            pay_len <= 16'd0;
            body_idx <= 16'd0;
            rx_crc <= 8'd0;
            mount_size <= 32'd0;
            mount_rewind <= 1'b0;
            receiving <= 1'b0;
            write_offset <= 32'd0;
            data_offset <= 32'd0;
            chunk_len <= 9'd0;
            chunk_idx <= 9'd0;
            eject <= 1'b0;
            intake_start <= 1'b0;
            intake_size <= {(ADDRESS_WIDTH+1){1'b0}};
            rewind <= 1'b0;
            bad_crc_count <= 16'd0;
            tx_req <= 1'b0;
        end else begin
            eject <= 1'b0;
            intake_start <= 1'b0;
            rewind <= 1'b0;
            if (tx_busy)
                tx_req <= 1'b0;

            if (intake_error)
                receiving <= 1'b0;

            case (rx_state)
                RX_MAGIC: begin
                    if (rx_accept && rx_data == MAGIC) begin
                        rx_crc <= 8'd0;
                        hdr_idx <= 3'd0;
                        rx_state <= RX_HDR;
                    end
                end

                RX_HDR: if (rx_accept) begin
                    rx_crc <= crc8_byte(rx_crc, rx_data);
                    hdr_idx <= hdr_idx + 3'd1;
                    case (hdr_idx)
                        3'd0: begin
                            if (rx_data != VERSION)
                                rx_state <= RX_MAGIC;
                        end
                        3'd1: rx_type <= rx_data;
                        3'd3: pay_len[7:0] <= rx_data;
                        3'd4: begin
                            pay_len[15:8] <= rx_data;
                            if ({rx_data, pay_len[7:0]} > MAX_PAYLOAD_16) begin
                                rx_state <= RX_MAGIC;
                            end else if ({rx_data, pay_len[7:0]} == 16'd0) begin
                                rx_state <= RX_CRC;
                            end else begin
                                body_idx <= 16'd0;
                                rx_state <= RX_BODY;
                            end
                        end
                        default: ;
                    endcase
                end

                RX_BODY: if (rx_accept) begin
                    rx_crc <= crc8_byte(rx_crc, rx_data);
                    if (rx_type == MSG_MOUNT) begin
                        case (body_idx)
                            16'd0: mount_size[7:0] <= rx_data;
                            16'd1: mount_size[15:8] <= rx_data;
                            16'd2: mount_size[23:16] <= rx_data;
                            16'd3: mount_size[31:24] <= rx_data;
                            default: chunk_buf[body_idx - 16'd4] <= rx_data;
                        endcase
                    end else if (rx_type == MSG_CAS_DATA) begin
                        case (body_idx)
                            16'd0: data_offset[7:0] <= rx_data;
                            16'd1: data_offset[15:8] <= rx_data;
                            16'd2: data_offset[23:16] <= rx_data;
                            16'd3: data_offset[31:24] <= rx_data;
                            16'd4: chunk_len <= (rx_data == 8'd0) ? 9'd256 : {1'b0, rx_data};
                            default: chunk_buf[body_idx - 16'd5] <= rx_data;
                        endcase
                    end
                    body_idx <= body_idx + 16'd1;
                    if (body_idx + 16'd1 == pay_len)
                        rx_state <= RX_CRC;
                end

                RX_CRC: if (rx_accept) begin
                    rx_state <= RX_MAGIC;
                    if (rx_data == rx_crc) begin
                        dispatch_frame();
                    end else begin
                        bad_crc_count <= bad_crc_count + 16'd1;
                        tx_buf[0] <= ERR_BAD_FRAME;
                        tx_buf[1] <= rx_type;
                        tx_type <= MSG_ERROR;
                        tx_len <= 5'd2;
                        tx_req <= 1'b1;
                    end
                end

                RX_CHUNK_SEND: begin
                    if (intake_ready) begin
                        write_offset <= write_offset + 32'd1;
                        if (chunk_idx == chunk_len) begin
                            if (write_offset + 32'd1 == mount_size) begin
                                receiving <= 1'b0;
                                if (mount_rewind)
                                    rewind <= 1'b1;
                                queue_ack(8'd0, 1'b1, mount_size);
                                rx_state <= RX_WAIT_DONE;
                            end else begin
                                rx_state <= RX_MAGIC;
                            end
                        end else begin
                            chunk_q <= chunk_buf[chunk_idx[7:0]];
                            chunk_idx <= chunk_idx + 9'd1;
                        end
                    end
                end

                RX_WAIT_DONE: begin
                    if (tx_idle)
                        rx_state <= RX_MAGIC;
                end

                default: rx_state <= RX_MAGIC;
            endcase
        end
    end

    always @(posedge clk) begin
        if (!reset_n) begin
            tx_state <= TX_IDLE;
            tx_busy <= 1'b0;
            tx_valid <= 1'b0;
            tx_data <= 8'd0;
            tx_type_latched <= 8'd0;
            tx_len_latched <= 5'd0;
            tx_idx <= 5'd0;
            tx_hdr_idx <= 3'd0;
            tx_crc <= 8'd0;
        end else begin
            case (tx_state)
                TX_IDLE: begin
                    tx_valid <= 1'b0;
                    if (tx_req) begin
                        tx_busy <= 1'b1;
                        tx_type_latched <= tx_type;
                        tx_len_latched <= tx_len;
                        tx_state <= TX_HDR;
                        tx_hdr_idx <= 3'd0;
                        tx_idx <= 5'd0;
                        tx_crc <= 8'd0;
                        tx_valid <= 1'b1;
                        tx_data <= MAGIC;
                    end
                end

                TX_HDR: if (tx_valid && tx_ready) begin
                    tx_hdr_idx <= tx_hdr_idx + 3'd1;
                    case (tx_hdr_idx)
                        3'd0: begin
                            tx_data <= VERSION;
                            tx_crc <= crc8_byte(tx_crc, VERSION);
                        end
                        3'd1: begin
                            tx_data <= tx_type_latched;
                            tx_crc <= crc8_byte(tx_crc, tx_type_latched);
                        end
                        3'd2: begin
                            tx_data <= 8'h00;
                            tx_crc <= crc8_byte(tx_crc, 8'h00);
                        end
                        3'd3: begin
                            tx_data <= {3'd0, tx_len_latched};
                            tx_crc <= crc8_byte(tx_crc, {3'd0, tx_len_latched});
                        end
                        3'd4: begin
                            tx_data <= 8'h00;
                            tx_crc <= crc8_byte(tx_crc, 8'h00);
                        end
                        default: begin
                            if (tx_len_latched == 0) begin
                                tx_state <= TX_CRC;
                                tx_data <= tx_crc;
                            end else begin
                                tx_state <= TX_BODY;
                                tx_data <= tx_buf[0];
                                tx_idx <= 5'd1;
                            end
                        end
                    endcase
                end

                TX_BODY: if (tx_valid && tx_ready) begin
                    tx_crc <= crc8_byte(tx_crc, tx_data);
                    if (tx_idx == tx_len_latched) begin
                        tx_state <= TX_CRC;
                        tx_data <= crc8_byte(tx_crc, tx_data);
                    end else begin
                        tx_data <= tx_buf[tx_idx[3:0]];
                        tx_idx <= tx_idx + 5'd1;
                    end
                end

                TX_CRC: if (tx_valid && tx_ready) begin
                    tx_valid <= 1'b0;
                    tx_busy <= 1'b0;
                    tx_state <= TX_IDLE;
                end

                default: begin
                    tx_valid <= 1'b0;
                    tx_busy <= 1'b0;
                    tx_state <= TX_IDLE;
                end
            endcase
        end
    end

endmodule
