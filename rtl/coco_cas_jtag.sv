////////////////////////////////////////////////////////////////////////////////
// Quartus JTAG UART binding for coco_cas_transport.
//
// The JTAG UART instance index is NOT fixed by source/elaboration order: the
// vendor UART uses alt_jtag_atlantic with SLD_AUTO_INSTANCE_INDEX=YES. Current
// native build binds only the console UART and this CAS UART (DSK has no JTAG
// UART binding); the expected two-UART enumeration must be verified on hardware
// before selecting the CAS instance. Host tools accept --instance N
// (tools/cas_server.py); default 2 is unverified for this build.
////////////////////////////////////////////////////////////////////////////////

module coco_cas_jtag #(
    parameter integer ADDRESS_WIDTH = 16,
    parameter integer MAX_IMAGE_BYTES = 8192
) (
    input  wire                     clk,
    input  wire                     reset_n,

    output wire                     eject,
    output wire                     intake_start,
    output wire [ADDRESS_WIDTH:0]   intake_size,
    output wire                     intake_valid,
    output wire [7:0]               intake_data,
    input  wire                     intake_ready,
    input  wire                     intake_done,
    input  wire                     intake_busy,
    input  wire                     intake_error,
    input  wire                     mounted,
    input  wire [ADDRESS_WIDTH:0]   image_size,

    output wire                     rewind,
    input  wire                     motor_on,
    input  wire                     playing,
    input  wire                     underrun,
    input  wire                     end_of_image,
    input  wire [ADDRESS_WIDTH:0]   byte_position,

    output wire [15:0]              bad_crc_count,
    output wire                     host_link_active
);

    wire       rx_valid;
    wire [7:0] rx_data;
    wire       rx_ready;
    wire       tx_valid;
    wire [7:0] tx_data;
    reg        tx_ready;

    coco_cas_transport #(
        .ADDRESS_WIDTH(ADDRESS_WIDTH),
        .MAX_IMAGE_BYTES(MAX_IMAGE_BYTES)
    ) transport (
        .clk(clk),
        .reset_n(reset_n),
        .rx_valid(rx_valid),
        .rx_data(rx_data),
        .rx_ready(rx_ready),
        .tx_valid(tx_valid),
        .tx_data(tx_data),
        .tx_ready(tx_ready),
        .eject(eject),
        .intake_start(intake_start),
        .intake_size(intake_size),
        .intake_valid(intake_valid),
        .intake_data(intake_data),
        .intake_ready(intake_ready),
        .intake_done(intake_done),
        .intake_busy(intake_busy),
        .intake_error(intake_error),
        .mounted(mounted),
        .image_size(image_size),
        .rewind(rewind),
        .motor_on(motor_on),
        .playing(playing),
        .underrun(underrun),
        .end_of_image(end_of_image),
        .byte_position(byte_position),
        .bad_crc_count(bad_crc_count)
    );

    typedef enum logic [2:0] {
        J_IDLE,
        J_RX,
        J_TX_STATUS,
        J_TX_WRITE,
        J_TX_WAIT,
        J_GAP
    } jstate_t;

    jstate_t state;
    reg       av_address, av_chipselect, av_read_n, av_write_n;
    reg [7:0] tx_byte;
    reg       rx_valid_reg;
    reg [7:0] rx_data_reg;
    wire [31:0] av_readdata;
    wire        av_waitrequest;

    assign rx_valid = rx_valid_reg;
    assign rx_data = rx_data_reg;
    assign host_link_active = (state != J_IDLE);

    altera_avalon_jtag_uart jtag_uart (
        .clk(clk),
        .rst_n(reset_n),
        .av_address(av_address),
        .av_chipselect(av_chipselect),
        .av_read_n(av_read_n),
        .av_write_n(av_write_n),
        .av_writedata({24'b0, tx_byte}),
        .av_readdata(av_readdata),
        .av_waitrequest(av_waitrequest),
        .av_irq()
    );

    always @(posedge clk) begin
        if (!reset_n) begin
            state <= J_IDLE;
            av_address <= 1'b0;
            av_chipselect <= 1'b0;
            av_read_n <= 1'b1;
            av_write_n <= 1'b1;
            tx_byte <= 8'd0;
            tx_ready <= 1'b0;
            rx_valid_reg <= 1'b0;
            rx_data_reg <= 8'd0;
        end else begin
            tx_ready <= 1'b0;
            rx_valid_reg <= 1'b0;
            case (state)
                J_IDLE: begin
                    av_write_n <= 1'b1;
                    av_read_n <= 1'b0;
                    if (tx_valid) begin
                        av_address <= 1'b1;
                        av_chipselect <= 1'b1;
                        tx_byte <= tx_data;
                        state <= J_TX_STATUS;
                    end else if (rx_ready) begin
                        av_address <= 1'b0;
                        av_chipselect <= 1'b1;
                        state <= J_RX;
                    end else begin
                        av_chipselect <= 1'b0;
                        av_read_n <= 1'b1;
                    end
                end

                J_RX: if (!av_waitrequest) begin
                    av_chipselect <= 1'b0;
                    av_read_n <= 1'b1;
                    if (av_readdata[15]) begin
                        rx_data_reg <= av_readdata[7:0];
                        rx_valid_reg <= 1'b1;
                    end
                    state <= J_GAP;
                end

                J_TX_STATUS: if (!av_waitrequest) begin
                    av_chipselect <= 1'b0;
                    av_read_n <= 1'b1;
                    if (av_readdata[31:16] != 16'd0)
                        state <= J_TX_WRITE;
                    else
                        state <= J_GAP;
                end

                J_TX_WRITE: begin
                    av_address <= 1'b0;
                    av_chipselect <= 1'b1;
                    av_write_n <= 1'b0;
                    state <= J_TX_WAIT;
                end

                J_TX_WAIT: if (!av_waitrequest) begin
                    av_chipselect <= 1'b0;
                    av_write_n <= 1'b1;
                    tx_ready <= 1'b1;
                    state <= J_GAP;
                end

                J_GAP: state <= J_IDLE;

                default: state <= J_IDLE;
            endcase
        end
    end

endmodule
