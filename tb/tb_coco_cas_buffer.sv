`timescale 1ns / 1ps

module tb_coco_cas_buffer;
    localparam integer CLK_PERIOD = 20;
    localparam integer ONE_HALF = (50_000_000 + 2400) / 4800;
    localparam integer ZERO_HALF = (50_000_000 + 1200) / 2400;

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    reg reset_n = 1'b0;
    reg eject = 1'b0;
    reg intake_start = 1'b0;
    reg [16:0] intake_size = 17'd0;
    reg intake_valid = 1'b0;
    reg [7:0] intake_data = 8'h00;
    wire intake_ready;
    wire intake_done;
    wire intake_busy;
    wire intake_error;
    wire mounted;
    wire [16:0] image_size;

    reg motor_on = 1'b0;
    reg rewind = 1'b0;
    wire [15:0] byte_address;
    wire byte_request;
    wire byte_ready;
    wire [7:0] byte_data;
    wire cassette_in;
    wire [16:0] byte_position;
    wire playing, underrun, end_of_image;

    coco_cas_buffer #(
        .BUFFER_BYTES(64),
        .ADDRESS_WIDTH(16)
    ) buf_dut (
        .clk(clk),
        .reset_n(reset_n),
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
        .byte_address(byte_address),
        .byte_request(byte_request),
        .byte_ready(byte_ready),
        .byte_data(byte_data)
    );

    coco_cas_playback #(
        .CLOCK_HZ(50_000_000),
        .ADDRESS_WIDTH(16),
        .FIFO_DEPTH(4),
        .LEADER_BYTES(0),
        .MOTOR_DELAY_US(0)
    ) player (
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

    task automatic step;
        @(posedge clk);
        #1;
    endtask

    task automatic begin_intake(input [16:0] size);
        @(negedge clk);
        intake_size = size;
        intake_start = 1'b1;
        step();
        @(negedge clk);
        intake_start = 1'b0;
    endtask

    task automatic send_byte(input [7:0] value);
        @(negedge clk);
        while (!intake_ready) @(negedge clk);
        intake_valid = 1'b1;
        intake_data = value;
        step();
        @(negedge clk);
        intake_valid = 1'b0;
    endtask

    // Intentionally present a byte while intake_ready is low to exercise intake_error.
    task automatic send_stray_byte(input [7:0] value);
        @(negedge clk);
        intake_valid = 1'b1;
        intake_data = value;
        step();
        @(negedge clk);
        intake_valid = 1'b0;
    endtask

    task automatic check_bit(input bit expected_bit, inout time rise_time, input bit final_bit = 1'b0);
        time fall_time, next_rise;
        integer expected_half;
        @(negedge cassette_in);
        fall_time = $time;
        expected_half = expected_bit ? ONE_HALF : ZERO_HALF;
        if ((fall_time - rise_time) / CLK_PERIOD != expected_half) begin
            $display("FAIL: buffer playback bit width mismatch");
            $fatal(1);
        end
        if (final_bit) begin
            repeat (expected_half + 4) step();
            if (cassette_in !== 1'b0 || end_of_image !== 1'b1) begin
                $display("FAIL: buffer playback did not end with silence and EOI");
                $fatal(1);
            end
            return;
        end
        @(posedge cassette_in);
        next_rise = $time;
        if ((next_rise - fall_time) / CLK_PERIOD != expected_half) begin
            $display("FAIL: buffer playback bit width mismatch");
            $fatal(1);
        end
        rise_time = next_rise;
    endtask

    task automatic check_byte(input [7:0] value, inout time rise_time, input bit is_last_byte = 1'b0);
        integer b;
        for (b = 0; b < 8; b = b + 1)
            check_bit(value[b], rise_time, is_last_byte && b == 7);
    endtask

    integer i;
    time rise_time;
    initial begin
        repeat (4) step();
        @(negedge clk);
        reset_n = 1'b1;
        step();
        if (mounted !== 1'b0 || image_size !== 17'd0 || intake_ready !== 1'b0 || intake_error !== 1'b0) begin
            $display("FAIL: unexpected reset state");
            $fatal(1);
        end

        // 1. Stream 16 bytes with idle gaps between bytes.
        begin_intake(17'd16);
        if (intake_busy !== 1'b1 || intake_ready !== 1'b1) begin
            $display("FAIL: intake did not enter receiving state");
            $fatal(1);
        end
        for (i = 0; i < 16; i = i + 1) begin
            send_byte(8'h10 + i[7:0]);
            repeat (i % 3) step();
        end
        if (mounted !== 1'b1 || image_size !== 17'd16 || intake_busy !== 1'b0) begin
            $display("FAIL: image not mounted after final byte");
            $fatal(1);
        end
        $display("PASS: sequential intake mounts 16-byte image");

        // 2. Play back through coco_cas_playback using the buffer transport.
        @(negedge clk);
        rewind = 1'b1;
        motor_on = 1'b1;
        step();
        @(negedge clk);
        rewind = 1'b0;
        @(posedge cassette_in);
        rise_time = $time;
        for (i = 0; i < 16; i = i + 1)
            check_byte(8'h10 + i[7:0], rise_time, i == 15);
        if (end_of_image !== 1'b1 || underrun !== 1'b0) begin
            $display("FAIL: buffer-backed playback did not reach clean EOI");
            $fatal(1);
        end
        @(negedge clk);
        motor_on = 1'b0;
        $display("PASS: buffer serves playback transport end-to-end");

        // 3. Remount ejects the previous image immediately and replaces contents.
        begin_intake(17'd4);
        if (mounted !== 1'b0 || image_size !== 17'd0) begin
            $display("FAIL: intake_start did not eject previous image");
            $fatal(1);
        end
        for (i = 0; i < 4; i = i + 1)
            send_byte(8'hA0 + i[7:0]);
        @(negedge clk);
        rewind = 1'b1;
        motor_on = 1'b1;
        step();
        @(negedge clk);
        rewind = 1'b0;
        @(posedge cassette_in);
        rise_time = $time;
        for (i = 0; i < 4; i = i + 1)
            check_byte(8'hA0 + i[7:0], rise_time, i == 3);
        if (end_of_image !== 1'b1) begin
            $display("FAIL: expected EOI after 4-byte remount playback");
            $fatal(1);
        end
        // 3b. Remount without pulsing rewind: image_size dropping to 0 during intake
        // must clear EOI and restart the player at byte 0 of the next image.
        @(negedge clk);
        motor_on = 1'b0;
        begin_intake(17'd4);
        step(); // player observes image_size == 0 on the clock after mounted_reg clears
        if (end_of_image !== 1'b0 || byte_position !== 17'd0) begin
            $display("FAIL: eject during intake_start did not clear player EOI/position");
            $fatal(1);
        end
        for (i = 0; i < 4; i = i + 1)
            send_byte(8'hB0 + i[7:0]);
        @(negedge clk);
        motor_on = 1'b1;
        @(posedge cassette_in);
        rise_time = $time;
        for (i = 0; i < 4; i = i + 1)
            check_byte(8'hB0 + i[7:0], rise_time, i == 3);
        @(negedge clk);
        motor_on = 1'b0;
        $display("PASS: remount replaces image and plays new contents (with and without rewind)");

        // 3c. Explicit eject clears mount and player without setting intake_error.
        @(negedge clk);
        eject = 1'b1;
        step();
        @(negedge clk);
        eject = 1'b0;
        step();
        if (mounted !== 1'b0 || image_size !== 17'd0 || intake_error !== 1'b0 ||
            end_of_image !== 1'b0 || byte_position !== 17'd0) begin
            $display("FAIL: eject did not cleanly unmount and reset player");
            $fatal(1);
        end
        $display("PASS: explicit eject unmounts image and resets player");

        // 4. Error handling: oversize, zero-length, stray byte.
        begin_intake(17'd65);
        if (intake_error !== 1'b1 || intake_ready !== 1'b0 || mounted !== 1'b0) begin
            $display("FAIL: oversize image was not rejected");
            $fatal(1);
        end
        begin_intake(17'd0);
        if (intake_error !== 1'b1 || mounted !== 1'b0) begin
            $display("FAIL: zero-length image was not rejected");
            $fatal(1);
        end
        begin_intake(17'd2);
        if (intake_error !== 1'b0) begin
            $display("FAIL: valid intake_start did not clear sticky error");
            $fatal(1);
        end
        send_byte(8'h01);
        send_byte(8'h02);
        send_stray_byte(8'h03); // Stray byte after completion
        if (intake_error !== 1'b1) begin
            $display("FAIL: stray intake byte did not raise intake_error");
            $fatal(1);
        end
        $display("PASS: oversize, zero-length, and stray-byte error reporting");

        $display("ALL tb_coco_cas_buffer TESTS PASSED");
        $finish;
    end

    initial begin
        #400_000_000;
        $display("FAIL: tb_coco_cas_buffer global timeout @ %0t", $time);
        $fatal(1);
    end
endmodule
