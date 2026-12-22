`timescale 1ns / 1ps

// Stock Color BASIC 1.2 cassette polling compatibility test (bas12.rom).
//
// Mirrors the ROM's actual machine code:
//   $A76C: INC <$83 / LDB $FF20 / RORB / RTS   (28 E-cycles per poll incl. BSR+Bcc)
//   $A75D: CLR <$83 ; wait for falling edge, then count polls across low phase
//   $A757: LDB <$83 / DECB / CMPB <$8F         (C = 1 if short ('1'), 0 if long ('0'))
//   $A74D: 8x BSR $A755 / RORA                 (LSB-first byte assembly)
//   $A712: CLRA / BSR $A755 / RORA / CMPA #$3C (bit-slip sync on 0x3C block mark)
//   $A719: type, length, payload, additive checksum (type + len + sum(payload))
//
// CLOCK_HZ is scaled 10x down (5 MHz) with the same 0.895/1.790 MHz E-clock so
// the CPU polls-per-bit ratio matches 50 MHz hardware while a full 128-byte
// leader + two-file image simulates in ~160 ms instead of ~1.6 s.
module tb_coco_cas_rom_poll;
    localparam integer CLK_PERIOD = 20;
    localparam integer CLOCK_HZ = 5_000_000;

    `include "rom_poll_params.vh"

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    reg reset_n = 1'b0;
    reg intake_start = 1'b0;
    reg [16:0] intake_size = 17'd0;
    reg intake_valid = 1'b0;
    reg [7:0] intake_data = 8'h00;
    wire intake_ready, intake_done, intake_busy, intake_error, mounted;
    wire [16:0] image_size;

    reg motor_on = 1'b0;
    reg rewind = 1'b0;
    wire [15:0] byte_address;
    wire byte_request, byte_ready;
    wire [7:0] byte_data;
    wire cassette_in;
    wire [16:0] byte_position;
    wire playing, underrun, end_of_image;

    coco_cas_buffer #(
        .ADDRESS_WIDTH(16)
    ) buf_dut (
        .clk(clk), .reset_n(reset_n), .eject(1'b0),
        .intake_start(intake_start), .intake_size(intake_size),
        .intake_valid(intake_valid), .intake_data(intake_data),
        .intake_ready(intake_ready), .intake_done(intake_done),
        .intake_busy(intake_busy), .intake_error(intake_error),
        .mounted(mounted), .image_size(image_size),
        .byte_address(byte_address), .byte_request(byte_request),
        .byte_ready(byte_ready), .byte_data(byte_data)
    );

    coco_cas_playback #(
        .CLOCK_HZ(CLOCK_HZ),
        .ADDRESS_WIDTH(16),
        .FIFO_DEPTH(4),
        .LEADER_BYTES(128),
        .MOTOR_DELAY_US(1000)
    ) player (
        .clk(clk), .reset_n(reset_n),
        .motor_on(motor_on), .rewind(rewind), .image_size(image_size),
        .byte_address(byte_address), .byte_request(byte_request),
        .byte_ready(byte_ready), .byte_data(byte_data),
        .cassette_in(cassette_in), .byte_position(byte_position),
        .playing(playing), .underrun(underrun), .end_of_image(end_of_image)
    );

    // Fractional E-clock generator (6809 E-clock derived from the same crystal).
    integer eclock_hz = 894_886;
    reg [31:0] eclk_phase = 32'd0;
    reg eclk_tick = 1'b0;
    wire [63:0] phase_step = (64'(eclock_hz) << 32) / 64'(CLOCK_HZ);

    always @(posedge clk) begin
        if (!reset_n) begin
            eclk_phase <= 32'd0;
            eclk_tick <= 1'b0;
        end else begin
            {eclk_tick, eclk_phase} <= {1'b0, eclk_phase} + {1'b0, phase_step[31:0]};
        end
    end

    task automatic wait_ecycles(input integer n);
        repeat (n) @(posedge eclk_tick);
    endtask

    // One ROM poll iteration ($A76C + BSR + Bcc = 28 E-cycles; LDB samples at cycle 18).
    task automatic rom_sample(output bit sampled);
        wait_ecycles(18);
        sampled = cassette_in;
        wait_ecycles(10);
    endtask

    integer max_one_polls = 0;
    integer min_zero_polls = 9999;
    integer threshold = 10;

    task automatic rom_rd_bit(output bit value, output integer polls);
        bit c;
        integer guard;
        begin
            // $A763: BSR $A76C / BCS $A763 -> wait for high phase to end (falling edge).
            guard = 0;
            while (cassette_in === 1'b1) begin
                rom_sample(c);
                guard = guard + 1;
                if (guard > 40) begin
                    $display("FAIL: stuck waiting for falling edge @ %0t", $time);
                    $fatal(1);
                end
            end
            // $A767: BSR $A76C / BCC $A767 -> count polls across low phase to rising edge.
            polls = 0;
            c = 1'b0;
            while (c === 1'b0) begin
                rom_sample(c);
                polls = polls + 1;
                if (polls > 200) begin
                    $display("FAIL: stuck waiting for rising edge @ %0t", $time);
                    $fatal(1);
                end
            end
            polls = (polls - 1) & 8'hFF; // DECB
            value = (polls < threshold);
        end
    endtask

    task automatic rom_rd_byte(output [7:0] value);
        bit c;
        integer polls;
        reg [7:0] a;
        begin
            a = 8'h00;
            for (integer b = 0; b < 8; b = b + 1) begin
                rom_rd_bit(c, polls);
                a = {c, a[7:1]}; // RORA
                if (c)
                    max_one_polls = (polls > max_one_polls) ? polls : max_one_polls;
                else
                    min_zero_polls = (polls < min_zero_polls) ? polls : min_zero_polls;
                // LDB <$83 (5) + DECB (2) + CMPB <$8F (5) + RTS (5) + RORA (2)
                // + DEC <$82 (6) + BNE (3) + BSR (7) = 35 E-cycles between bits.
                wait_ecycles(35);
            end
            value = a;
        end
    endtask

    task automatic rom_sync_3c;
        bit c;
        integer polls, guard;
        reg [7:0] a;
        begin
            a = 8'h00;
            guard = 0;
            while (a != 8'h3C) begin
                rom_rd_bit(c, polls);
                a = {c, a[7:1]};
                if (c)
                    max_one_polls = (polls > max_one_polls) ? polls : max_one_polls;
                else
                    min_zero_polls = (polls < min_zero_polls) ? polls : min_zero_polls;
                wait_ecycles(35);
                guard = guard + 1;
                // 128-byte leader = 1024 bits; allow the full leader plus sync search.
                if (guard > 2048) begin
                    $display("FAIL: 0x3C block sync not found (last=%02x)", a);
                    $fatal(1);
                end
            end
        end
    endtask

    task automatic rom_read_block(
        output [7:0] block_type,
        output [7:0] block_len,
        output [7:0] payload [0:255]
    );
        reg [7:0] sum, ck, b;
        begin
            rom_sync_3c();
            rom_rd_byte(block_type);
            rom_rd_byte(block_len);
            sum = block_type + block_len;
            for (integer i = 0; i < block_len; i = i + 1) begin
                rom_rd_byte(b);
                payload[i] = b;
                sum = sum + b;
            end
            rom_rd_byte(ck);
            if (ck !== sum) begin
                $display("FAIL: ROM checksum mismatch type=%02x len=%0d got=%02x expected=%02x",
                         block_type, block_len, ck, sum);
                $fatal(1);
            end
        end
    endtask

    reg [7:0] cas_rom [0:1023];
    reg [7:0] payload [0:255];
    reg [7:0] expected_basic [0:31];

    task automatic step;
        @(posedge clk);
        #1;
    endtask

    task automatic load_image;
        @(negedge clk);
        intake_size = 17'(ROM_POLL_IMAGE_SIZE);
        intake_start = 1'b1;
        step();
        @(negedge clk);
        intake_start = 1'b0;
        for (integer i = 0; i < ROM_POLL_IMAGE_SIZE; i = i + 1) begin
            @(negedge clk);
            while (!intake_ready) @(negedge clk);
            intake_valid = 1'b1;
            intake_data = cas_rom[i];
            step();
        end
        @(negedge clk);
        intake_valid = 1'b0;
        if (!mounted || intake_error || image_size !== 17'(ROM_POLL_IMAGE_SIZE)) begin
            $display("FAIL: CAS fixture did not mount cleanly");
            $fatal(1);
        end
    endtask

    task automatic calibrate_leader;
        bit c;
        integer polls, one_sum, zero_sum, ones, zeros;
        begin
            // $A77C: 0x55 is 0101_0101 (LSB first: even bits are '1', odd bits are '0').
            // Sync to a bit boundary first, then measure both short ('1') and long ('0')
            // low-phase poll counts and pick the midpoint like the ROM's <$8F calibration.
            rom_rd_bit(c, polls);
            wait_ecycles(35);
            one_sum = 0; zero_sum = 0; ones = 0; zeros = 0;
            for (integer i = 0; i < 32; i = i + 1) begin
                rom_rd_bit(c, polls);
                if ((i & 1) == 0) begin
                    one_sum = one_sum + polls;
                    ones = ones + 1;
                end else begin
                    zero_sum = zero_sum + polls;
                    zeros = zeros + 1;
                end
                wait_ecycles(35);
            end
            threshold = ((one_sum / ones) + (zero_sum / zeros)) / 2;
            $display("  calibrated ones=%0d zeros=%0d polls -> threshold=%0d @ E=%0d Hz",
                     one_sum / ones, zero_sum / zeros, threshold, eclock_hz);
        end
    endtask

    task automatic verify_hello_file;
        begin
            rom_read_block(expected_basic[0], expected_basic[1], payload);
            if (expected_basic[0] !== 8'h00 || expected_basic[1] !== 8'd15) begin
                $display("FAIL: expected HELLO filename block, got type=%02x len=%0d",
                         expected_basic[0], expected_basic[1]);
                $fatal(1);
            end
            if (payload[0] !== "H" || payload[1] !== "E" || payload[2] !== "L" ||
                payload[3] !== "L" || payload[4] !== "O" || payload[8] !== 8'h01 ||
                payload[11] !== 8'h3F || payload[12] !== 8'h00) begin
                $display("FAIL: HELLO filename header mismatch");
                $fatal(1);
            end
            rom_read_block(expected_basic[0], expected_basic[1], payload);
            if (expected_basic[0] !== 8'h01 || expected_basic[1] !== 8'd32 ||
                payload[0] !== 8'h86 || payload[1] !== 8'h48 || payload[31] !== 8'h35) begin
                $display("FAIL: HELLO machine-code payload mismatch");
                $fatal(1);
            end
            $display("PASS: ROM polling read CLOADM HELLO (header + 32B payload + checksum)");
        end
    endtask

    task automatic run_rom_session(input integer eclk, input string label);
        reg [16:0] paused_pos;
        begin
            eclock_hz = eclk;
            max_one_polls = 0;
            min_zero_polls = 9999;
            threshold = 10;
            @(negedge clk);
            rewind = 1'b1;
            motor_on = 1'b0;
            step();
            @(negedge clk);
            rewind = 1'b0;
            motor_on = 1'b1;
            $display("RUN ROM session %s (E-clock %0d Hz) @ %0t", label, eclk, $time);

            calibrate_leader();
            verify_hello_file();

            // End of first CLOADM: motor off preserves tape position for the next CLOAD.
            @(negedge clk);
            motor_on = 1'b0;
            paused_pos = byte_position;
            repeat (50000) step();
            if (byte_position !== paused_pos || cassette_in !== 1'b0 || end_of_image !== 1'b0) begin
                $display("FAIL: motor-off between files moved tape or asserted EOI");
                $fatal(1);
            end
            @(negedge clk);
            motor_on = 1'b1;

            // Second CLOAD reads WORLD + EOF without rewinding.
            rom_read_block(expected_basic[0], expected_basic[1], payload);
            if (expected_basic[0] !== 8'h00 || expected_basic[1] !== 8'd15 ||
                payload[0] !== "W" || payload[1] !== "O" || payload[2] !== "R" ||
                payload[3] !== "L" || payload[4] !== "D" || payload[8] !== 8'h00) begin
                $display("FAIL: WORLD filename block mismatch after motor resume");
                $fatal(1);
            end
            rom_read_block(expected_basic[0], expected_basic[1], payload);
            if (expected_basic[0] !== 8'h01 || expected_basic[1] !== 8'(ROM_POLL_BASIC_LEN) ||
                payload[2] !== 8'h00 || payload[3] !== 8'h0A || payload[4] !== 8'h87 ||
                payload[5] !== 8'h22 || payload[6] !== "C" || payload[7] !== "A" ||
                payload[8] !== "S" || payload[9] !== " ") begin
                $display("FAIL: WORLD tokenized BASIC payload mismatch");
                $fatal(1);
            end
            rom_read_block(expected_basic[0], expected_basic[1], payload);
            if (expected_basic[0] !== 8'hFF || expected_basic[1] !== 8'd0) begin
                $display("FAIL: expected EOF block, got type=%02x len=%0d",
                         expected_basic[0], expected_basic[1]);
                $fatal(1);
            end
            repeat (40000) step();
            if (end_of_image !== 1'b1 || underrun !== 1'b0) begin
                $display("FAIL: expected clean EOI without underrun (eoi=%b ur=%b pos=%0d)",
                         end_of_image, underrun, byte_position);
                $fatal(1);
            end
            if (min_zero_polls <= threshold + 1 || max_one_polls >= threshold - 1) begin
                $display("FAIL: insufficient 0/1 poll margin: ones<=%0d zeros>=%0d thresh=%0d",
                         max_one_polls, min_zero_polls, threshold);
                $fatal(1);
            end
            @(negedge clk);
            motor_on = 1'b0;
            $display("PASS: ROM session %s read HELLO, paused motor, read WORLD+EOF (0/1 polls %0d..%0d vs thresh %0d)",
                     label, max_one_polls, min_zero_polls, threshold);
        end
    endtask

    initial begin
        $readmemh("sim/work/cas/rom_poll_image.hex", cas_rom);
        expected_basic[0] = 8'h11;
        expected_basic[1] = 8'h00;
        repeat (5) step();
        @(negedge clk);
        reset_n = 1'b1;
        step();
        load_image();

        run_rom_session(894_886, "CoCo 1/2 (0.895 MHz)");
        run_rom_session(1_789_772, "CoCo 3 (1.790 MHz)");

        $display("ALL tb_coco_cas_rom_poll TESTS PASSED");
        $finish;
    end

    initial begin
        #600_000_000;
        $display("FAIL: tb_coco_cas_rom_poll global timeout @ %0t (pos=%0d eoi=%b)",
                 $time, byte_position, end_of_image);
        $fatal(1);
    end
endmodule
