`timescale 1ns / 1ps

module tb_coco_cas_playback;
    localparam integer CLK_PERIOD = 20;
    localparam integer ONE_HALF = (50_000_000 + 2400) / 4800;
    localparam integer ZERO_HALF = (50_000_000 + 1200) / 2400;

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    reg reset_n = 1'b0;
    reg motor_on = 1'b0;
    reg rewind = 1'b0;
    reg [16:0] image_size = 17'd0;
    wire [15:0] byte_address;
    wire byte_request;
    reg byte_ready = 1'b0;
    reg [7:0] byte_data = 8'h00;
    wire cassette_in;
    wire [16:0] byte_position;
    wire playing;
    wire underrun;
    wire end_of_image;

    coco_cas_playback #(
        .CLOCK_HZ(50_000_000),
        .ADDRESS_WIDTH(16),
        .FIFO_DEPTH(4),
        .LEADER_BYTES(0),
        .MOTOR_DELAY_US(0)
    ) dut (
        .clk(clk),
        .reset_n(reset_n),
        .motor_on(motor_on),
        .rewind(rewind),
        .image_size(image_size),
        .byte_address(byte_address),
        .byte_request(byte_request),
        .byte_ready(byte_ready),
        .byte_data(byte_data),
        .cassette_in(cassette_in),
        .byte_position(byte_position),
        .playing(playing),
        .underrun(underrun),
        .end_of_image(end_of_image)
    );

    reg [7:0] image_mem [0:255];
    integer read_latency = 1;
    integer random_stall_pct = 0;
    reg stall_reads = 1'b0;
    reg [31:0] rng = 32'h1234_5678;
    reg read_active = 1'b0;
    integer wait_cycles = 0;
    reg [15:0] pending_addr = 16'd0;
    integer max_seen_addr = -1;
    integer accepted_reads = 0;

    always @(posedge clk) begin
        if (!reset_n) begin
            byte_ready <= 1'b0;
            read_active <= 1'b0;
            max_seen_addr <= -1;
            accepted_reads <= 0;
        end else begin
            byte_ready <= 1'b0;
            rng <= {rng[30:0], rng[31] ^ rng[21] ^ rng[1] ^ rng[0]};
            if (byte_request && !read_active && !byte_ready) begin
                read_active <= 1'b1;
                pending_addr <= byte_address;
                wait_cycles <= read_latency;
                if (max_seen_addr < 0 || byte_address > max_seen_addr[15:0])
                    max_seen_addr <= {16'd0, byte_address};
            end else if (read_active && !stall_reads) begin
                if (wait_cycles > 0) begin
                    wait_cycles <= wait_cycles - 1;
                end else if ((rng % 100) >= random_stall_pct) begin
                    byte_ready <= 1'b1;
                    byte_data <= image_mem[pending_addr[7:0]];
                    read_active <= 1'b0;
                    accepted_reads <= accepted_reads + 1;
                end
            end
        end
    end

    task automatic expect_clocks(input integer actual, input integer expected, input string label);
        if (actual != expected) begin
            $display("FAIL @ %0t: %s got %0d clocks, expected %0d", $time, label, actual, expected);
            $fatal(1);
        end
    endtask

    task automatic wait_cycles_tb(input integer n);
        repeat (n) @(posedge clk);
    endtask

    task automatic pulse_rewind;
        @(negedge clk);
        rewind = 1'b1;
        @(negedge clk);
        rewind = 1'b0;
    endtask

    // Measure one full bit cell starting from its rising edge.
    task automatic check_bit(input bit expected_bit, inout time rise_time, input string label,
                             input bit final_bit = 1'b0);
        time fall_time, next_rise;
        integer high_clocks, low_clocks, expected_half;
        @(negedge cassette_in);
        fall_time = $time;
        high_clocks = (fall_time - rise_time) / CLK_PERIOD;
        expected_half = expected_bit ? ONE_HALF : ZERO_HALF;
        expect_clocks(high_clocks, expected_half, {label, " high"});
        if (final_bit) begin
            wait_cycles_tb(expected_half - 1);
            if (cassette_in !== 1'b0) begin
                $display("FAIL: %s final low phase ended early", label);
                $fatal(1);
            end
            wait_cycles_tb(4);
            if (cassette_in !== 1'b0 || end_of_image !== 1'b1) begin
                $display("FAIL: %s expected silence and EOI after final bit", label);
                $fatal(1);
            end
            return;
        end
        @(posedge cassette_in);
        next_rise = $time;
        low_clocks = (next_rise - fall_time) / CLK_PERIOD;
        expect_clocks(low_clocks, expected_half, {label, " low"});
        rise_time = next_rise;
    endtask

    task automatic check_byte(input [7:0] expected_byte, inout time rise_time, input integer index,
                              input bit is_last_byte = 1'b0);
        integer b;
        string label;
        for (b = 0; b < 8; b = b + 1) begin
            label = $sformatf("byte %0d bit %0d", index, b);
            check_bit(expected_byte[b], rise_time, label, is_last_byte && b == 7);
        end
    endtask

    task automatic test_empty_image;
        @(negedge clk);
        image_size = 17'd0;
        motor_on = 1'b1;
        wait_cycles_tb(20);
        if (byte_request !== 1'b0 || cassette_in !== 1'b0 || playing !== 1'b0 || end_of_image !== 1'b0) begin
            $display("FAIL: empty image must stay idle");
            $fatal(1);
        end
        motor_on = 1'b0;
        $display("PASS: empty image stays idle");
    endtask

    task automatic test_timing_and_lsb;
        integer i;
        time rise_time;
        reg [7:0] pattern [0:5];
        pattern[0] = 8'h01;
        pattern[1] = 8'h80;
        pattern[2] = 8'h55;
        pattern[3] = 8'hAA;
        pattern[4] = 8'h3C;
        pattern[5] = 8'h00;
        for (i = 0; i < 6; i = i + 1)
            image_mem[i] = pattern[i];

        @(negedge clk);
        image_size = 17'd6;
        read_latency = 1;
        random_stall_pct = 0;
        pulse_rewind();
        motor_on = 1'b1;
        @(posedge cassette_in);
        rise_time = $time;
        for (i = 0; i < 6; i = i + 1) begin
            check_byte(pattern[i], rise_time, i, i == 5);
            if (i < 5 && byte_position !== i + 1) begin
                $display("FAIL: byte_position=%0d expected %0d after byte %0d", byte_position, i + 1, i);
                $fatal(1);
            end
        end
        wait_cycles_tb(10);
        if (end_of_image !== 1'b1 || cassette_in !== 1'b0 || byte_position !== 17'd6) begin
            $display("FAIL: end-of-image state eoi=%b in=%b pos=%0d", end_of_image, cassette_in, byte_position);
            $fatal(1);
        end
        if (max_seen_addr != 5) begin
            $display("FAIL: requested address %0d beyond last byte 5", max_seen_addr);
            $fatal(1);
        end
        motor_on = 1'b0;
        wait_cycles_tb(5);
        if (end_of_image !== 1'b1) begin
            $display("FAIL: end_of_image should remain sticky while motor off");
            $fatal(1);
        end
        $display("PASS: exact 1200/2400 Hz timing, LSB-first order, gapless bytes, sticky EOI");
    endtask

    task automatic test_motor_pause;
        integer k, paused_remaining, before_pause;
        time rise_time, fall_time, t_pause, t_resume;
        @(negedge clk);
        image_mem[0] = 8'hA5;
        image_mem[1] = 8'h5A;
        image_size = 17'd2;
        read_latency = 1;
        pulse_rewind();
        motor_on = 1'b1;

        // Pause during the first high half-period (bit 0 = 1, ONE_HALF clocks).
        @(posedge cassette_in);
        rise_time = $time;
        wait_cycles_tb(1000);
        @(negedge clk);
        t_pause = $time;
        motor_on = 1'b0;
        #1;
        if (cassette_in !== 1'b0) begin
            $display("FAIL: cassette_in must drop immediately when motor stops");
            $fatal(1);
        end
        wait_cycles_tb(3000);
        if (byte_position !== 17'd0) begin
            $display("FAIL: byte_position advanced while motor off");
            $fatal(1);
        end
        @(negedge clk);
        motor_on = 1'b1;
        t_resume = $time;
        before_pause = ((t_pause - rise_time) / CLK_PERIOD) + 1;
        paused_remaining = ONE_HALF - before_pause;
        @(negedge cassette_in);
        expect_clocks(($time - t_resume) / CLK_PERIOD, paused_remaining, "resumed high phase");
        @(posedge cassette_in);
        expect_clocks(($time - t_resume) / CLK_PERIOD - paused_remaining, ONE_HALF, "resumed low phase");
        rise_time = $time;

        // Pause during the low half-period of bit 1 (bit 1 = 0, ZERO_HALF clocks).
        @(negedge cassette_in);
        fall_time = $time;
        wait_cycles_tb(500);
        @(negedge clk);
        t_pause = $time;
        motor_on = 1'b0;
        wait_cycles_tb(2000);
        @(negedge clk);
        motor_on = 1'b1;
        t_resume = $time;
        before_pause = ((t_pause - fall_time) / CLK_PERIOD) + 1;
        @(posedge cassette_in);
        expect_clocks((($time - t_resume) / CLK_PERIOD) + before_pause, ZERO_HALF, "resumed low from pause");
        rise_time = $time;

        for (k = 2; k < 8; k = k + 1)
            check_bit((8'hA5 >> k) & 1'b1, rise_time, $sformatf("post-pause byte 0 bit %0d", k));
        check_byte(8'h5A, rise_time, 1, 1'b1);
        wait_cycles_tb(5);
        if (end_of_image !== 1'b1) begin
            $display("FAIL: expected EOI after resumed playback");
            $fatal(1);
        end
        motor_on = 1'b0;
        $display("PASS: motor pause mid-bit preserves cycle phase and bit position");
    endtask

    task automatic test_rewind_and_inflight;
        integer i, reads_before;
        time rise_time;
        for (i = 0; i < 8; i = i + 1)
            image_mem[i] = 8'h30 + i;
        @(negedge clk);
        image_size = 17'd3;
        read_latency = 1;
        random_stall_pct = 0;
        pulse_rewind();
        motor_on = 1'b1;

        // Byte 0 starts from the FIFO; freeze the link so byte 1 is genuinely in flight.
        @(posedge cassette_in);
        rise_time = $time;
        @(negedge clk);
        stall_reads = 1'b1;
        wait (byte_request === 1'b1);
        wait_cycles_tb(20);
        if (!read_active || byte_address !== 16'd1) begin
            $display("FAIL: expected in-flight read of byte 1 before rewind (req=%b addr=%0d)",
                     byte_request, byte_address);
            $fatal(1);
        end
        reads_before = accepted_reads;
        pulse_rewind();
        if (byte_position !== 17'd0 || end_of_image !== 1'b0) begin
            $display("FAIL: rewind did not reset position/EOI");
            $fatal(1);
        end
        // The stale request must stay outstanding until the transport completes it.
        wait_cycles_tb(20);
        if (byte_request !== 1'b1 || accepted_reads !== reads_before) begin
            $display("FAIL: in-flight request dropped before handshake on rewind");
            $fatal(1);
        end
        @(negedge clk);
        stall_reads = 1'b0;
        // The stale read completes (and is discarded), then byte 0 is requested again.
        wait (accepted_reads >= reads_before + 1);
        wait (byte_request === 1'b1 && byte_address === 16'd0);
        @(posedge cassette_in);
        rise_time = $time;
        check_byte(8'h30, rise_time, 0);
        check_byte(8'h31, rise_time, 1);
        check_byte(8'h32, rise_time, 2, 1'b1);
        if (end_of_image !== 1'b1 || byte_position !== 17'd3) begin
            $display("FAIL: expected EOI at byte 3 after rewind replay");
            $fatal(1);
        end

        // Rewind after EOI without remounting must replay the same image from byte 0.
        pulse_rewind();
        if (end_of_image !== 1'b0 || byte_position !== 17'd0) begin
            $display("FAIL: rewind after EOI did not clear EOI and position");
            $fatal(1);
        end
        @(posedge cassette_in);
        rise_time = $time;
        check_byte(8'h30, rise_time, 0);
        check_byte(8'h31, rise_time, 1);
        check_byte(8'h32, rise_time, 2, 1'b1);
        motor_on = 1'b0;
        $display("PASS: rewind discards in-flight read and restarts from byte 0 (incl. post-EOI)");
    endtask

    task automatic test_transport_prefetch_and_underrun;
        integer i;
        time rise_time;
        for (i = 0; i < 8; i = i + 1)
            image_mem[i] = 8'hC0 ^ i;
        @(negedge clk);
        image_size = 17'd8;
        read_latency = 4000;
        random_stall_pct = 40;
        pulse_rewind();
        motor_on = 1'b1;
        @(posedge cassette_in);
        rise_time = $time;
        for (i = 0; i < 8; i = i + 1) begin
            $display("  part1 byte %0d @ %0t", i, $time);
            check_byte(8'hC0 ^ i[7:0], rise_time, i, i == 7);
        end
        if (underrun !== 1'b0) begin
            $display("FAIL: prefetch FIFO should hide 4000-cycle latency without underrun");
            $fatal(1);
        end
        $display("  prefetch part done @ %0t", $time);

        // Force a long stall on byte 4 after the 4-byte FIFO drains (image has 8 bytes).
        image_size = 17'd8;
        for (i = 0; i < 8; i = i + 1)
            image_mem[i] = 8'h70 + i;
        read_latency = 1;
        random_stall_pct = 0;
        pulse_rewind();
        @(posedge cassette_in);
        rise_time = $time;
        // Bytes 1..4 fill the 4-entry FIFO. The player correctly holds off requesting
        // byte 5 while the FIFO is full, so wait for the full FIFO, then freeze the
        // link before the byte-5 request completes.
        wait (dut.fifo_count == 4 && !byte_request);
        @(negedge clk);
        stall_reads = 1'b1;
        check_byte(8'h70, rise_time, 0);
        check_byte(8'h71, rise_time, 1);
        check_byte(8'h72, rise_time, 2);
        check_byte(8'h73, rise_time, 3);
        // The byte-5 request has been stalled since byte 1 popped a FIFO slot.
        if (byte_request !== 1'b1 || !read_active) begin
            $display("FAIL: expected stalled byte-5 request while FIFO drains (req=%b active=%b)",
                     byte_request, read_active);
            $fatal(1);
        end
        for (i = 0; i < 7; i = i + 1)
            check_bit((8'h74 >> i) & 1'b1, rise_time, $sformatf("byte 4 bit %0d", i));
        // Byte 4 is the last buffered byte (bit 7 = 0); its final falling edge starts the
        // low half-period, after which the output stays low in underrun until rewind.
        @(negedge cassette_in);
        expect_clocks(($time - rise_time) / CLK_PERIOD, ZERO_HALF, "byte 4 bit 7 high");
        wait_cycles_tb(ZERO_HALF + 100);
        if (underrun !== 1'b1 || cassette_in !== 1'b0 || end_of_image !== 1'b0 ||
            byte_position !== 17'd5) begin
            $display("FAIL: expected underrun=1, eoi=0, pos=5 and low output during stall (ur=%b in=%b eoi=%b pos=%0d)",
                     underrun, cassette_in, end_of_image, byte_position);
            $fatal(1);
        end
        $display("  underrun detected @ %0t", $time);
        // Recover once the transport responds again.
        stall_reads = 1'b0;
        pulse_rewind();
        @(posedge cassette_in);
        rise_time = $time;
        for (i = 0; i < 8; i = i + 1) begin
            $display("  part3 byte %0d @ %0t", i, $time);
            check_byte(8'h70 + i[7:0], rise_time, i, i == 7);
        end
        if (underrun !== 1'b0 || end_of_image !== 1'b1) begin
            $display("FAIL: playback did not recover cleanly after transport stall");
            $fatal(1);
        end
        motor_on = 1'b0;
        $display("PASS: prefetch hides latency, underrun flags prolonged stalls, rewind recovers");
    endtask

    initial begin
        wait_cycles_tb(5);
        @(negedge clk);
        reset_n = 1'b1;
        $display("RUN empty @ %0t", $time);
        test_empty_image();
        $display("RUN timing @ %0t", $time);
        test_timing_and_lsb();
        $display("RUN pause @ %0t", $time);
        test_motor_pause();
        $display("RUN rewind @ %0t", $time);
        test_rewind_and_inflight();
        $display("RUN prefetch/underrun @ %0t", $time);
        test_transport_prefetch_and_underrun();
        $display("ALL tb_coco_cas_playback TESTS PASSED");
        $finish;
    end

    initial begin
        #600_000_000;
        $display("FAIL: tb_coco_cas_playback global timeout @ %0t (pos=%0d req=%b active=%b stall=%b)",
                 $time, byte_position, byte_request, read_active, stall_reads);
        $fatal(1);
    end
endmodule
