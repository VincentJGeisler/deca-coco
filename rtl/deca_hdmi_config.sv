// ADV7513 register values based on the DECA HDMI_TX reference configuration.
// All bus transitions are generated as enables of the 50 MHz system clock.
module deca_hdmi_config (
    input wire clk,
    input wire reset_n,
    input wire hdmi_int_n,
    inout wire scl,
    inout wire sda,
    output reg configured
);
    localparam int REGISTER_COUNT = 28;
    function automatic [15:0] setting(input [4:0] index);
        case (index)
            0: setting = 16'h9803;
            1: setting = 16'h1500; // 24-bit RGB, separate syncs
            2: setting = 16'h1630;
            3: setting = 16'h1700;
            4: setting = 16'h1846; // Disable color-space conversion
            5: setting = 16'h4080;
            6: setting = 16'h4110; // Power up transmitter
            7: setting = 16'h49A8;
            8: setting = 16'h5510;
            9: setting = 16'h5608;
            10: setting = 16'h9902;
            11: setting = 16'h9AE0;
            12: setting = 16'h9C30;
            13: setting = 16'h9D61;
            14: setting = 16'hA2A4;
            15: setting = 16'hA3A4;
            16: setting = 16'hA504;
            17: setting = 16'hAB40;
            18: setting = 16'hAF16; // HDMI, no HDCP
            19: setting = 16'hBA60;
            20: setting = 16'hFA7C;
            21: setting = 16'hD1FF;
            22: setting = 16'hDE10;
            23: setting = 16'hE460;
            24: setting = 16'hE0D0;
            25: setting = 16'hF900;
            26: setting = 16'h0C00; // No I2S channels until audio is implemented
            default: setting = 16'h96F6; // Clear interrupt status
        endcase
    endfunction

    reg scl_low, sda_low;
    assign scl = scl_low ? 1'b0 : 1'bz;
    assign sda = sda_low ? 1'b0 : 1'bz;
    reg [7:0] divider;
    wire tick = divider == 8'd249;
    always @(posedge clk) begin
        if (!reset_n || tick)
            divider <= 0;
        else
            divider <= divider + 1'b1;
    end

    reg [1:0] interrupt_sync;
    always @(posedge clk) begin
        if (!reset_n)
            interrupt_sync <= 2'b11;
        else
            interrupt_sync <= {interrupt_sync[0], hdmi_int_n};
    end

    typedef enum logic [3:0] {
        PAUSE, START, CLOCK_LOW, BIT_SETUP, BIT_HIGH, BIT_FALL,
        ACK_SETUP, ACK_HIGH, ACK_SAMPLE, STOP_SETUP, STOP_HIGH, STOP_RELEASE
    } state_t;
    state_t state;
    reg [4:0] index, bit_index;
    reg [23:0] shift_data;
    reg nack;
    reg [17:0] pause_ticks;

    always @(posedge clk) begin
        if (!reset_n) begin
            state <= PAUSE;
            scl_low <= 0;
            sda_low <= 0;
            index <= 0;
            bit_index <= 23;
            shift_data <= 0;
            nack <= 0;
            pause_ticks <= 0;
            configured <= 0;
        end else if (tick) begin
            case (state)
                PAUSE: begin
                    // Delay after power-up or an unsuccessful I2C transaction.
                    if (pause_ticks == 18'd20000) begin
                        pause_ticks <= 0;
                        if (!configured || !interrupt_sync[1]) begin
                            if (configured) index <= 0;
                            configured <= 0;
                            state <= START;
                        end
                    end else pause_ticks <= pause_ticks + 1'b1;
                end
                START: begin
                    shift_data <= {8'h72, setting(index)};
                    bit_index <= 23;
                    nack <= 0;
                    sda_low <= 1;
                    state <= CLOCK_LOW;
                end
                CLOCK_LOW: begin
                    scl_low <= 1;
                    state <= BIT_SETUP;
                end
                BIT_SETUP: begin
                    sda_low <= !shift_data[bit_index];
                    state <= BIT_HIGH;
                end
                BIT_HIGH: begin
                    scl_low <= 0;
                    state <= BIT_FALL;
                end
                BIT_FALL: if (scl) begin
                    scl_low <= 1;
                    if (bit_index == 16 || bit_index == 8 || bit_index == 0)
                        state <= ACK_SETUP;
                    else begin
                        bit_index <= bit_index - 1'b1;
                        state <= BIT_SETUP;
                    end
                end
                ACK_SETUP: begin
                    sda_low <= 0;
                    state <= ACK_HIGH;
                end
                ACK_HIGH: begin
                    scl_low <= 0;
                    state <= ACK_SAMPLE;
                end
                ACK_SAMPLE: if (scl) begin
                    scl_low <= 1;
                    if (sda || bit_index == 0) begin
                        nack <= sda;
                        state <= STOP_SETUP;
                    end else begin
                        bit_index <= bit_index - 1'b1;
                        state <= BIT_SETUP;
                    end
                end
                STOP_SETUP: begin
                    sda_low <= 1;
                    state <= STOP_HIGH;
                end
                STOP_HIGH: begin
                    scl_low <= 0;
                    state <= STOP_RELEASE;
                end
                STOP_RELEASE: if (scl) begin
                    sda_low <= 0;
                    if (nack) begin
                        state <= PAUSE;
                        pause_ticks <= 0;
                    end else if (index == REGISTER_COUNT-1) begin
                        configured <= 1;
                        index <= 0;
                        state <= PAUSE;
                        pause_ticks <= 0;
                    end else begin
                        index <= index + 1'b1;
                        // A full bus-free tick between STOP and START.
                        pause_ticks <= 18'd20000;
                        state <= PAUSE;
                    end
                end
                default: state <= PAUSE;
            endcase
        end
    end
endmodule
