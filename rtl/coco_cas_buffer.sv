// On-chip CAS image store and sequential stream intake.
//
// Host intake protocol:
//   1. Pulse intake_start with intake_size set to the .cas length in bytes.
//      Any previously mounted image is ejected immediately.
//   2. Stream exactly intake_size bytes on intake_data with intake_valid when
//      intake_ready is high. intake_ready deasserts when the buffer is full.
//   3. After the final byte is accepted, intake_done pulses for one clock and
//      the image is mounted (mounted = 1, image_size = intake_size).
//   4. Pulse rewind on coco_cas_playback to start playback from byte 0.
//
// intake_error is sticky until the next intake_start. It flags an image larger
// than BUFFER_BYTES, a zero-length image, or intake_valid while not receiving.
// Larger images should use an external/DDR3 transport on coco_cas_playback.
//
// M9K budget: each 1024 bytes costs one M9K block on MAX 10. The 10M50 has 182
// M9Ks; native CoCo 3 boot (128 KiB RAM + 32 KiB ROM + video) already uses 164,
// leaving 18 for CAS and DSK. The 8 KiB default (8 M9Ks) fits beside native
// boot and DSK; CoCo 1/2 ROM builds free 16 more M9Ks for up to 24-32 KiB.
module coco_cas_buffer #(
    parameter integer BUFFER_BYTES = 8192,
    parameter integer ADDRESS_WIDTH = 16
) (
    input  wire                     clk,
    input  wire                     reset_n,
    input  wire                     eject,

    input  wire                     intake_start,
    input  wire [ADDRESS_WIDTH:0]   intake_size,
    input  wire                     intake_valid,
    input  wire [7:0]               intake_data,
    output wire                     intake_ready,
    output reg                      intake_done,
    output wire                     intake_busy,
    output reg                      intake_error,

    output wire                     mounted,
    output wire [ADDRESS_WIDTH:0]   image_size,

    input  wire [ADDRESS_WIDTH-1:0] byte_address,
    input  wire                     byte_request,
    output reg                      byte_ready,
    output reg  [7:0]               byte_data
);
    initial begin
        if (BUFFER_BYTES < 1 || BUFFER_BYTES > (1 << ADDRESS_WIDTH))
            $error("BUFFER_BYTES must be between 1 and 2**ADDRESS_WIDTH");
    end

    (* ramstyle = "M9K" *) reg [7:0] mem [0:BUFFER_BYTES-1];

    reg [ADDRESS_WIDTH:0] expected_size;
    reg [ADDRESS_WIDTH:0] write_pos;
    reg receiving;
    reg mounted_reg;
    reg [ADDRESS_WIDTH:0] size_reg;
    reg req_d;

    assign intake_ready = receiving && !intake_error && (write_pos < expected_size);
    assign intake_busy = receiving;
    assign mounted = mounted_reg;
    assign image_size = mounted_reg ? size_reg : {(ADDRESS_WIDTH+1){1'b0}};

    wire intake_accept = intake_valid && intake_ready;
    wire last_byte = intake_accept && (write_pos + 1'b1 == expected_size);

    always @(posedge clk) begin
        if (!reset_n) begin
            expected_size <= 0;
            write_pos <= 0;
            receiving <= 1'b0;
            mounted_reg <= 1'b0;
            size_reg <= 0;
            intake_done <= 1'b0;
            intake_error <= 1'b0;
        end else begin
            intake_done <= 1'b0;
            if (eject) begin
                mounted_reg <= 1'b0;
                size_reg <= 0;
                write_pos <= 0;
                expected_size <= 0;
                receiving <= 1'b0;
                intake_error <= 1'b0;
            end else if (intake_start) begin
                mounted_reg <= 1'b0;
                size_reg <= 0;
                write_pos <= 0;
                expected_size <= intake_size;
                if (intake_size == 0 || intake_size > BUFFER_BYTES) begin
                    receiving <= 1'b0;
                    intake_error <= 1'b1;
                end else begin
                    receiving <= 1'b1;
                    intake_error <= 1'b0;
                end
            end else if (intake_accept) begin
                mem[write_pos[ADDRESS_WIDTH-1:0]] <= intake_data;
                write_pos <= write_pos + 1'b1;
                if (last_byte) begin
                    receiving <= 1'b0;
                    mounted_reg <= 1'b1;
                    size_reg <= expected_size;
                    intake_done <= 1'b1;
                end
            end else if (intake_valid) begin
                intake_error <= 1'b1;
            end
        end
    end

    always @(posedge clk) begin
        if (!reset_n || intake_start || eject) begin
            req_d <= 1'b0;
            byte_ready <= 1'b0;
            if (!reset_n)
                byte_data <= 8'h00;
        end else begin
            req_d <= byte_request;
            byte_ready <= mounted_reg && byte_request && !req_d;
            if (mounted_reg && byte_request && !req_d)
                byte_data <= mem[byte_address];
        end
    end
endmodule
