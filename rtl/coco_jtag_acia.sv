// 6850 polling interface for serial BASIC, backed by the Quartus JTAG UART.
module coco_jtag_acia (
    input  wire       clk,
    input  wire       reset_n,
    input  wire       read_data,
    input  wire       write_data,
    input  wire [7:0] data_in,
    input  wire       video_ready,
    output wire       video_accept,
    output wire [7:0] status,
    output reg  [7:0] rx_byte
);
    reg rx_valid;
    reg tx_pending;
    reg [7:0] tx_byte;

    // 6850 RDRF and TDRE; other status bits are clear for polled BASIC.
    assign status = {6'b000000, !tx_pending && video_ready, rx_valid};
    assign video_accept = write_data && !tx_pending && video_ready;

    typedef enum logic [2:0] {
        IDLE, READ_RX, CHECK_TX, WRITE_TX, GAP
    } state_t;
    state_t state;
    wire [31:0] av_readdata;
    wire av_waitrequest;
    wire av_selected = state == READ_RX || state == CHECK_TX || state == WRITE_TX;

    altera_avalon_jtag_uart jtag_uart (
        .clk(clk),
        .rst_n(reset_n),
        .av_address(state == CHECK_TX),
        .av_chipselect(av_selected),
        .av_read_n(!(state == READ_RX || state == CHECK_TX)),
        .av_write_n(state != WRITE_TX),
        .av_writedata({24'b0, tx_byte}),
        .av_readdata(av_readdata),
        .av_waitrequest(av_waitrequest),
        .av_irq()
    );

    always @(posedge clk) begin
        if (!reset_n) begin
            state <= IDLE;
            rx_valid <= 1'b0;
            rx_byte <= 8'h00;
            tx_pending <= 1'b0;
            tx_byte <= 8'h00;
        end else begin
            if (read_data && rx_valid)
                rx_valid <= 1'b0;
            if (video_accept) begin
                tx_byte <= data_in;
                tx_pending <= 1'b1;
            end

            case (state)
                IDLE: begin
                    if (tx_pending)
                        state <= CHECK_TX;
                    else if (!rx_valid)
                        state <= READ_RX;
                end
                READ_RX: if (!av_waitrequest) begin
                    if (av_readdata[15]) begin
                        rx_byte <= av_readdata[7:0];
                        rx_valid <= 1'b1;
                    end
                    state <= GAP;
                end
                CHECK_TX: if (!av_waitrequest) begin
                    if (av_readdata[31:16] != 0)
                        state <= WRITE_TX;
                    else
                        state <= GAP;
                end
                WRITE_TX: if (!av_waitrequest) begin
                    tx_pending <= 1'b0;
                    state <= GAP;
                end
                GAP: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
endmodule
