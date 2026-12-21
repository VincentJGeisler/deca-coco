// Bidirectional JTAG UART bridge for native CoCo boot:
//  - PC terminal RX bytes (with ANSI arrow sequences) become CoCo key events.
//  - CPU writes to the active CoCo text screen are mirrored to PC terminal TX.
module coco_serial_bridge (
    input  wire        clk,
    input  wire        reset_n,
    input  wire        kb_ready,
    output reg         kb_valid,
    output reg  [7:0]  kb_char,
    input  wire        cpu_wr_commit,
    input  wire [16:0] cpu_phys_addr,
    input  wire [7:0]  cpu_wr_data,
    input  wire [16:0] text_base,
    input  wire [10:0] text_bytes,
    input  wire [7:0]  text_row_bytes,
    input  wire        text_two_byte
);
    wire [31:0] av_readdata;
    wire av_waitrequest;
    reg [7:0] tx_byte = 8'd0;
    reg [3:0] av_state = 4'd0;
    localparam [3:0] S_IDLE = 4'd0, S_RX = 4'd1, S_TX_CHECK = 4'd2, S_TX_WRITE = 4'd3, S_GAP = 4'd4;

    wire av_sel = (av_state == S_RX) || (av_state == S_TX_CHECK) || (av_state == S_TX_WRITE);
    altera_avalon_jtag_uart jtag_uart (
        .clk(clk),
        .rst_n(reset_n),
        .av_address(av_state == S_TX_CHECK),
        .av_chipselect(av_sel),
        .av_read_n(!(av_state == S_RX || av_state == S_TX_CHECK)),
        .av_write_n(av_state != S_TX_WRITE),
        .av_writedata({24'b0, tx_byte}),
        .av_readdata(av_readdata),
        .av_waitrequest(av_waitrequest),
        .av_irq()
    );

    // ------------------------------------------------------------------------
    // RX FIFO (8 bytes) + ANSI escape decoding
    // ------------------------------------------------------------------------
    reg [7:0] rx_fifo [0:7];
    reg [2:0] rx_wr = 3'd0, rx_rd = 3'd0;
    reg [3:0] rx_count = 4'd0;
    reg [1:0] esc_state = 2'd0;

    // ------------------------------------------------------------------------
    // TX FIFO (32 bytes) fed by text-screen write snooping
    // ------------------------------------------------------------------------
    reg [7:0] tx_fifo [0:31];
    reg [4:0] tx_wr = 5'd0, tx_rd = 5'd0;
    reg [5:0] tx_count = 6'd0;

    wire [16:0] rel_addr = cpu_phys_addr - text_base;
    wire in_text = (cpu_phys_addr >= text_base) && (rel_addr < {6'd0, text_bytes});
    // MC6847 bytes with bit 7 set are semigraphics, including the animated
    // block cursor. They have no ASCII equivalent and must not flood TCP.
    wire char_write = in_text && (!text_two_byte || !cpu_phys_addr[0]) &&
                      (text_two_byte || !cpu_wr_data[7]);
    wire [7:0] screen_ascii = text_two_byte ? ((cpu_wr_data == 8'h00) ? 8'h20 : cpu_wr_data) :
                              ((cpu_wr_data[5:0] < 6'd32) ? {2'b01, cpu_wr_data[5:0]} : {2'b00, cpu_wr_data[5:0]});
    wire [7:0] row_bytes_eff = text_two_byte ? {text_row_bytes[6:0], 1'b0} : text_row_bytes;
    wire [16:0] row_step = {9'd0, row_bytes_eff};

    reg [16:0] next_row_rel = 17'd0;
    reg [16:0] prev_base = 17'h1FFFF;
    reg [7:0] prev_row_bytes = 8'd0;
    wire cfg_changed = (text_base != prev_base) || (row_bytes_eff != prev_row_bytes);
    wire row_crossed = cfg_changed ? (rel_addr >= row_step) : (rel_addr >= next_row_rel);

    // Space inside TX FIFO for up to 3 bytes per write (CR, LF, char).
    wire tx_room = (tx_count <= 6'd29);
    wire rx_room = (rx_count <= 4'd6);
    wire rx_pop = kb_ready && (rx_count != 4'd0) && !kb_valid;
    wire rx_push = (av_state == S_RX) && !av_waitrequest && av_readdata[15] && rx_room;
    wire tx_pop = (av_state == S_TX_CHECK) && !av_waitrequest && (av_readdata[31:16] != 16'd0);
    wire tx_newline = cpu_wr_commit && char_write && tx_room && ((next_row_rel == 17'd0) || row_crossed);
    wire tx_snoop = cpu_wr_commit && char_write && tx_room;
    wire [1:0] tx_push_cnt = !tx_snoop ? 2'd0 : (tx_newline ? 2'd3 : 2'd1);

    always @(posedge clk) begin
        if (!reset_n) begin
            av_state <= S_IDLE;
            rx_wr <= 3'd0;
            rx_rd <= 3'd0;
            rx_count <= 4'd0;
            esc_state <= 2'd0;
            kb_valid <= 1'b0;
            kb_char <= 8'd0;
            tx_wr <= 5'd0;
            tx_rd <= 5'd0;
            tx_count <= 6'd0;
            tx_byte <= 8'd0;
            next_row_rel <= 17'd0;
            prev_base <= 17'h1FFFF;
            prev_row_bytes <= 8'd0;
        end else begin
            prev_base <= text_base;
            prev_row_bytes <= row_bytes_eff;
            if (cfg_changed)
                next_row_rel <= (rel_addr < row_step) ? row_step : (rel_addr + 17'd1);
            else if (tx_snoop && row_crossed)
                next_row_rel <= next_row_rel + row_step;
            kb_valid <= 1'b0;
            rx_count <= rx_count + {3'd0, rx_push} - {3'd0, rx_pop};
            tx_count <= tx_count + {4'd0, tx_push_cnt} - {5'd0, tx_pop};

            case (av_state)
                S_IDLE: begin
                    if (tx_count != 6'd0)
                        av_state <= S_TX_CHECK;
                    else if (rx_count < 4'd8)
                        av_state <= S_RX;
                end
                S_RX: if (!av_waitrequest) begin
                    if (rx_push) begin
                        rx_fifo[rx_wr] <= av_readdata[7:0];
                        rx_wr <= rx_wr + 1'b1;
                    end
                    av_state <= S_GAP;
                end
                S_TX_CHECK: if (!av_waitrequest) begin
                    if (tx_pop) begin
                        tx_byte <= tx_fifo[tx_rd];
                        tx_rd <= tx_rd + 1'b1;
                        av_state <= S_TX_WRITE;
                    end else begin
                        av_state <= S_GAP;
                    end
                end
                S_TX_WRITE: if (!av_waitrequest)
                    av_state <= S_GAP;
                S_GAP: av_state <= S_IDLE;
                default: av_state <= S_IDLE;
            endcase

            if (rx_pop) begin
                rx_rd <= rx_rd + 1'b1;
                case (esc_state)
                    2'd0: begin
                        if (rx_fifo[rx_rd] == 8'h1B)
                            esc_state <= 2'd1;
                        else begin
                            kb_char <= rx_fifo[rx_rd];
                            kb_valid <= 1'b1;
                        end
                    end
                    2'd1: esc_state <= (rx_fifo[rx_rd] == 8'h5B) ? 2'd2 : 2'd0;
                    2'd2: begin
                        esc_state <= 2'd0;
                        case (rx_fifo[rx_rd])
                            8'h41: begin kb_char <= 8'h80; kb_valid <= 1'b1; end
                            8'h42: begin kb_char <= 8'h81; kb_valid <= 1'b1; end
                            8'h43: begin kb_char <= 8'h82; kb_valid <= 1'b1; end
                            8'h44: begin kb_char <= 8'h08; kb_valid <= 1'b1; end
                            default: ;
                        endcase
                    end
                    default: esc_state <= 2'd0;
                endcase
            end

            if (tx_snoop) begin
                if (tx_newline) begin
                    tx_fifo[tx_wr] <= 8'h0D;
                    tx_fifo[tx_wr + 5'd1] <= 8'h0A;
                    tx_fifo[tx_wr + 5'd2] <= screen_ascii;
                    tx_wr <= tx_wr + 5'd3;
                end else begin
                    tx_fifo[tx_wr] <= screen_ascii;
                    tx_wr <= tx_wr + 5'd1;
                end
            end
        end
    end
endmodule
