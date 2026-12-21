// CoCo cassette (.cas) playback engine.
//
// PIA wiring (CoCo 1/2/3):
//   motor_on    <- PIA1 CA2 ($FF21 CRA bit 3 in output mode): 1 = motor on, 0 = off.
//   cassette_in -> PIA1 PA0 ($FF20 bit 0): comparator input polled by the CoCo
//                  ROM (LDB $FF20 / RORB); cassette data does not use PIA IRQs.
//
// Waveform (.cas bitstream, LSB first, no UART start/stop bits):
//   '1': one 2400 Hz cycle (high for CLOCK_HZ/4800 clocks, then low)
//   '0': one 1200 Hz cycle (high for CLOCK_HZ/2400 clocks, then low)
//   Every bit starts with a rising edge; consecutive bytes have no idle gap.
//
// Transport handshake:
//   byte_request (valid) / byte_ready (ready) read bytes sequentially from 0.
//   Once byte_request is asserted, byte_address and byte_request remain stable
//   until a rising clock edge samples byte_ready high. Up to FIFO_DEPTH bytes
//   are prefetched while the current byte plays to hide transport latency.
//   rewind flushes prefetched bytes and restarts at byte 0; an in-flight read
//   still completes its handshake and is discarded before address 0 is fetched.
//   Driving image_size to 0 (eject or intake_start on coco_cas_buffer) also
//   resets position/EOI and discards any in-flight read, so a newly mounted
//   image starts at byte 0. reset_n resets both ends of the transport.
module coco_cas_playback #(
    parameter integer CLOCK_HZ = 50_000_000,
    parameter integer ADDRESS_WIDTH = 16,
    parameter integer FIFO_DEPTH = 4,
    parameter integer LEADER_BYTES = 128,
    parameter integer MOTOR_DELAY_US = 100_000
) (
    input  wire                     clk,
    input  wire                     reset_n,
    input  wire                     motor_on,
    input  wire                     rewind,
    input  wire [ADDRESS_WIDTH:0]   image_size,
    output wire [ADDRESS_WIDTH-1:0] byte_address,
    output wire                     byte_request,
    input  wire                     byte_ready,
    input  wire [7:0]               byte_data,
    output wire                     cassette_in,
    output wire [ADDRESS_WIDTH:0]   byte_position,
    output wire                     playing,
    output wire                     underrun,
    output wire                     end_of_image
);
    // A zero bit is one 1200 Hz cycle; a one bit is one 2400 Hz cycle.
    localparam integer ZERO_HALF = (CLOCK_HZ + 1200) / 2400;
    localparam integer ONE_HALF = (CLOCK_HZ + 2400) / 4800;
    localparam integer TIMER_WIDTH = (ZERO_HALF > 1) ? $clog2(ZERO_HALF + 1) : 1;
    localparam [TIMER_WIDTH-1:0] ZERO_HALF_CNT = TIMER_WIDTH'(ZERO_HALF - 1);
    localparam [TIMER_WIDTH-1:0] ONE_HALF_CNT = TIMER_WIDTH'(ONE_HALF - 1);

    localparam integer PTR_WIDTH = (FIFO_DEPTH > 1) ? $clog2(FIFO_DEPTH) : 1;
    localparam integer CNT_WIDTH = $clog2(FIFO_DEPTH + 1);
    localparam integer LEADER_WIDTH = (LEADER_BYTES > 0) ? $clog2(LEADER_BYTES + 1) : 1;
    localparam [LEADER_WIDTH-1:0] LEADER_INIT = LEADER_WIDTH'(LEADER_BYTES);

    // Split multiply/divide so CLOCK_HZ * MOTOR_DELAY_US cannot overflow 32 bits.
    localparam integer SETTLE_CYCLES = (CLOCK_HZ / 1_000_000) * MOTOR_DELAY_US
                                     + ((CLOCK_HZ % 1_000_000) * MOTOR_DELAY_US) / 1_000_000;
    localparam integer SETTLE_WIDTH = (SETTLE_CYCLES > 0) ? $clog2(SETTLE_CYCLES + 1) : 1;
    localparam [SETTLE_WIDTH-1:0] SETTLE_INIT = SETTLE_WIDTH'(SETTLE_CYCLES);

    initial begin
        if (CLOCK_HZ < 9600 || ZERO_HALF < 1 || ONE_HALF < 1)
            $error("CLOCK_HZ too low for CoCo cassette frequencies");
        if (FIFO_DEPTH < 1)
            $error("FIFO_DEPTH must be at least 1");
        if (LEADER_BYTES < 0 || MOTOR_DELAY_US < 0)
            $error("LEADER_BYTES and MOTOR_DELAY_US must be non-negative");
    end

    reg [ADDRESS_WIDTH:0] fetch_pos;
    reg [ADDRESS_WIDTH:0] play_pos;
    reg [ADDRESS_WIDTH-1:0] req_addr;
    reg req_pending;
    reg req_discard;

    reg [7:0] fifo_mem [0:FIFO_DEPTH-1];
    reg [PTR_WIDTH-1:0] fifo_wr_ptr;
    reg [PTR_WIDTH-1:0] fifo_rd_ptr;
    reg [CNT_WIDTH-1:0] fifo_count;

    reg [SETTLE_WIDTH-1:0] settle_count;
    reg [LEADER_WIDTH-1:0] leader_left;
    reg current_is_leader;
    reg eoi;

    reg [7:0] shift;
    reg [2:0] bit_index;
    reg [TIMER_WIDTH-1:0] timer;
    reg bit_active;
    reg second_half;

    assign byte_request = reset_n && req_pending;
    assign byte_address = req_addr;
    assign cassette_in = reset_n && !rewind && motor_on && (image_size != 0)
                         && bit_active && !second_half;
    assign byte_position = play_pos;
    assign playing = reset_n && !rewind && motor_on && (image_size != 0)
                     && settle_count == 0 && !eoi;
    assign underrun = playing && (leader_left == 0) && (fifo_count == 0) && !bit_active;
    assign end_of_image = eoi;

    wire in_leader = (leader_left != 0);
    wire byte_available = in_leader || (fifo_count != 0);
    wire [7:0] source_byte = in_leader ? 8'h55 : fifo_mem[fifo_rd_ptr];

    wire bit_done = bit_active && (timer == 0) && second_half;
    wire byte_done = bit_done && (bit_index == 3'd7);
    wire byte_boundary = !bit_active || byte_done;
    wire start_byte = playing && (settle_count == 0) && !eoi && byte_available && byte_boundary;
    wire fifo_pop = start_byte && !in_leader;
    wire restart = rewind || (image_size == 0);
    wire fifo_push = byte_request && byte_ready && !req_discard && !restart;
    wire fifo_full = (fifo_count == FIFO_DEPTH) && !fifo_pop;
    wire start_request = reset_n && !restart && !req_pending && !fifo_full
                         && (fetch_pos < image_size);

    function [PTR_WIDTH-1:0] next_ptr(input [PTR_WIDTH-1:0] ptr);
        next_ptr = (ptr == FIFO_DEPTH - 1) ? {PTR_WIDTH{1'b0}} : ptr + 1'b1;
    endfunction

    always @(posedge clk) begin
        if (!reset_n) begin
            req_pending <= 1'b0;
            req_discard <= 1'b0;
            fetch_pos <= 0;
            req_addr <= 0;
        end else if (restart) begin
            fetch_pos <= 0;
            if (req_pending && !byte_ready)
                req_discard <= 1'b1;
            else
                req_discard <= 1'b0;
            if (byte_ready)
                req_pending <= 1'b0;
        end else if (start_request) begin
            req_pending <= 1'b1;
            req_addr <= fetch_pos[ADDRESS_WIDTH-1:0];
        end else if (byte_request && byte_ready) begin
            req_pending <= 1'b0;
            if (req_discard) begin
                req_discard <= 1'b0;
                fetch_pos <= 0;
            end else begin
                fetch_pos <= fetch_pos + 1'b1;
            end
        end
    end

    always @(posedge clk) begin
        if (!reset_n || restart) begin
            fifo_wr_ptr <= 0;
            fifo_rd_ptr <= 0;
            fifo_count <= 0;
        end else begin
            if (fifo_push) begin
                fifo_mem[fifo_wr_ptr] <= byte_data;
                fifo_wr_ptr <= next_ptr(fifo_wr_ptr);
            end
            if (fifo_pop)
                fifo_rd_ptr <= next_ptr(fifo_rd_ptr);
            case ({fifo_push, fifo_pop})
                2'b10: fifo_count <= fifo_count + 1'b1;
                2'b01: fifo_count <= fifo_count - 1'b1;
                default: fifo_count <= fifo_count;
            endcase
        end
    end

    always @(posedge clk) begin
        if (!reset_n || restart) begin
            settle_count <= SETTLE_INIT;
            leader_left <= LEADER_INIT;
            current_is_leader <= 1'b0;
            shift <= 8'h00;
            bit_index <= 3'd0;
            timer <= 0;
            second_half <= 1'b0;
            bit_active <= 1'b0;
            play_pos <= 0;
            eoi <= 1'b0;
        end else begin
            if (motor_on && settle_count != 0)
                settle_count <= settle_count - 1'b1;

            if (motor_on) begin
                if (start_byte) begin
                    shift <= source_byte;
                    bit_index <= 3'd0;
                    second_half <= 1'b0;
                    timer <= source_byte[0] ? ONE_HALF_CNT : ZERO_HALF_CNT;
                    bit_active <= 1'b1;
                    current_is_leader <= in_leader;
                    if (in_leader)
                        leader_left <= leader_left - 1'b1;
                end else if (bit_active) begin
                    if (timer != 0) begin
                        timer <= timer - 1'b1;
                    end else if (!second_half) begin
                        second_half <= 1'b1;
                        timer <= shift[0] ? ONE_HALF_CNT : ZERO_HALF_CNT;
                    end else begin
                        second_half <= 1'b0;
                        if (bit_index == 3'd7) begin
                            bit_active <= 1'b0;
                        end else begin
                            shift <= {1'b0, shift[7:1]};
                            bit_index <= bit_index + 1'b1;
                            timer <= shift[1] ? ONE_HALF_CNT : ZERO_HALF_CNT;
                        end
                    end
                end
            end

            if (byte_done && !current_is_leader) begin
                play_pos <= play_pos + 1'b1;
                if (play_pos + 1'b1 == image_size)
                    eoi <= 1'b1;
            end
        end
    end
endmodule
