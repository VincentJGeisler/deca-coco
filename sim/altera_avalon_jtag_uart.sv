// Behavioral simulation model of Altera Avalon JTAG UART register interface.
// Matches hardware read/clear and TX-space semantics used by coco_serial_bridge.
`timescale 1ns/1ps
module altera_avalon_jtag_uart #(
    parameter writeBufferDepth = 64,
    parameter readBufferDepth = 64
) (
    output reg         av_irq,
    output reg  [31:0] av_readdata,
    output reg         av_waitrequest,
    input  wire        av_address,
    input  wire        av_chipselect,
    input  wire        av_read_n,
    input  wire        av_write_n,
    input  wire [31:0] av_writedata,
    input  wire        clk,
    input  wire        rst_n
);
    reg [7:0] rx_buf [0:63];
    reg [5:0] rx_wr = 0, rx_rd = 0;
    reg [6:0] rx_cnt = 0;
    reg [7:0] tx_buf [0:63];
    reg [5:0] tx_wr = 0, tx_rd = 0;
    reg [6:0] tx_cnt = 0;
    reg rvalid = 0;
    reg read_0 = 0;

    // Host-side testbench hooks
    reg host_rx_push = 0;
    reg [7:0] host_rx_byte = 0;
    wire host_tx_pop;
    wire [7:0] host_tx_byte = tx_buf[tx_rd];
    wire host_tx_valid = (tx_cnt != 0);

    always @* begin
        av_readdata = read_0 ? {10'd0, 1'b0, 5'd0, rx_cnt[5:0], rvalid, 1'b0, 1'b1, ~(|rx_cnt), 1'b0, 1'b0, 1'b0, rx_buf[rx_rd]}
                             : {10'd0, (7'd64 - tx_cnt), 16'h0000};
    end

    assign host_tx_pop = av_chipselect && !av_write_n && !av_waitrequest && !av_address && (tx_cnt < 64);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            av_waitrequest <= 1'b1;
            rx_wr <= 0; rx_rd <= 0; rx_cnt <= 0;
            tx_wr <= 0; tx_rd <= 0; tx_cnt <= 0;
            rvalid <= 0; read_0 <= 0;
        end else begin
            av_waitrequest <= ~(av_chipselect & (~av_write_n | ~av_read_n) & av_waitrequest);
            read_0 <= 0;
            if (host_tx_pop) begin
                tx_rd <= tx_rd + 1'b1;
                tx_cnt <= tx_cnt - 1'b1;
            end
            if (host_rx_push && rx_cnt < 64) begin
                rx_buf[rx_wr] <= host_rx_byte;
                rx_wr <= rx_wr + 1'b1;
                rx_cnt <= rx_cnt + 1'b1;
                rvalid <= 1'b1;
            end
            if (av_chipselect && !av_write_n && av_waitrequest && !av_address && tx_cnt < 64) begin
                tx_buf[tx_wr] <= av_writedata[7:0];
                tx_wr <= tx_wr + 1'b1;
                tx_cnt <= tx_cnt + 1'b1;
            end
            if (av_chipselect && !av_read_n && av_waitrequest) begin
                read_0 <= !av_address;
                if (!av_address) begin
                    if (rx_cnt != 0) begin
                        rx_rd <= rx_rd + 1'b1;
                        rx_cnt <= rx_cnt - 1'b1;
                        if (rx_cnt == 1 && !host_rx_push) rvalid <= 1'b0;
                    end else begin
                        rvalid <= 1'b0;
                    end
                end
            end
        end
    end
endmodule
