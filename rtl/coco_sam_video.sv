// MC6883 video address register and MC6847 display-mode programming.
// A separate scan converter fetches from the second port of system RAM.
module coco_sam_video (
    input wire clk,
    input wire reset_n,
    input wire access,
    input wire read_cycle,
    input wire [15:0] address,
    input wire [7:0] data_in,
    output reg [15:0] sam,
    output reg [7:0] vdg,
    output reg [7:0] pia_control,
    output reg native_video,
    output wire [7:0] pia_read
);
    reg [7:0] pia_ddr;
    assign pia_read = pia_control[2] ? vdg : pia_ddr;

    always @(posedge clk) begin
        if (!reset_n) begin
            sam <= 16'h0010; // Default screen at $0400
            vdg <= 0;
            pia_control <= 8'h04; // Serial BASIC can POKE the data port directly
            pia_ddr <= 8'hF8;
            native_video <= 0;
        end else if (access) begin
            if (address >= 16'hFFC0 && address <= 16'hFFDF) begin
                // The even address clears, the odd address sets the SAM bit.
                sam[address[4:1]] <= address[0];
                if (address <= 16'hFFD3)
                    native_video <= 1;
            end
            if (!read_cycle) begin
                case (address)
                    16'hFF22: begin
                        if (pia_control[2]) begin
                            vdg <= data_in & pia_ddr;
                            native_video <= 1;
                        end else pia_ddr <= data_in;
                    end
                    16'hFF23: pia_control <= data_in;
                    // Phase 1 serial BASIC has no native SCREEN command.
                    16'hA003: native_video <= data_in[0];
                    default: ;
                endcase
            end
        end
    end
endmodule
