`timescale 1ns / 1ps

// Focused integration bench: coco_cas_transport -> coco_cas_buffer -> coco_cas_playback.
// Host frames traverse the real transport and 64-byte buffer; playback output is
// checked at cassette_in across motor pause, explicit rewind, and eject.
// TX backpressure and protocol corner cases are covered by tb_coco_cas_transport.
module tb_coco_cas_integration;
    localparam integer CLK_PERIOD = 20;
    localparam integer ONE_HALF = (50_000_000 + 2400) / 4800;
    localparam integer ZERO_HALF = (50_000_000 + 1200) / 2400;

    reg clk = 1'b0;
    always #(CLK_PERIOD / 2) clk = ~clk;

    reg reset_n = 1'b0;
    reg rx_valid = 1'b0;
    reg [7:0] rx_data = 8'h00;
    wire rx_ready;
    wire tx_valid;
    wire [7:0] tx_data;
    reg tx_ready = 1'b1;

    wire eject, intake_start, intake_valid, rewind;
    wire [16:0] intake_size;
    wire [7:0] intake_data;
    wire intake_ready, intake_done, intake_busy, intake_error, mounted;
    wire [16:0] image_size;
    wire [15:0] bad_crc_count;
    reg motor_on = 1'b0;
    wire [16:0] byte_position;
    wire playing, underrun, end_of_image, cassette_in;

    wire [15:0] byte_address;
    wire byte_request, byte_ready;
    wire [7:0] byte_data;

    coco_cas_transport #(
        .ADDRESS_WIDTH(16),
        .MAX_IMAGE_BYTES(64)
    ) dut (
        .clk(clk), .reset_n(reset_n),
        .rx_valid(rx_valid), .rx_data(rx_data), .rx_ready(rx_ready),
        .tx_valid(tx_valid), .tx_data(tx_data), .tx_ready(tx_ready),
        .eject(eject), .intake_start(intake_start), .intake_size(intake_size),
        .intake_valid(intake_valid), .intake_data(intake_data),
        .intake_ready(intake_ready), .intake_done(intake_done),
        .intake_busy(intake_busy), .intake_error(intake_error),
        .mounted(mounted), .image_size(image_size),
        .rewind(rewind), .motor_on(motor_on), .playing(playing),
        .underrun(underrun), .end_of_image(end_of_image),
        .byte_position(byte_position), .bad_crc_count(bad_crc_count)
    );

    coco_cas_buffer #(
        .BUFFER_BYTES(64),
        .ADDRESS_WIDTH(16)
    ) buf_i (
        .clk(clk), .reset_n(reset_n), .eject(eject),
        .intake_start(intake_start), .intake_size(intake_size),
        .intake_valid(intake_valid), .intake_data(intake_data),
        .intake_ready(intake_ready), .intake_done(intake_done),
        .intake_busy(intake_busy), .intake_error(intake_error),
        .mounted(mounted), .image_size(image_size),
        .byte_address(byte_address), .byte_request(byte_request),
        .byte_ready(byte_ready), .byte_data(byte_data)
    );

    coco_cas_playback #(
        .CLOCK_HZ(50_000_000), .ADDRESS_WIDTH(16),
        .FIFO_DEPTH(4), .LEADER_BYTES(0), .MOTOR_DELAY_US(0)
    ) player (
        .clk(clk), .reset_n(reset_n), .motor_on(motor_on), .rewind(rewind),
        .image_size(image_size), .byte_address(byte_address),
        .byte_request(byte_request), .byte_ready(byte_ready), .byte_data(byte_data),
        .cassette_in(cassette_in), .byte_position(byte_position),
        .playing(playing), .underrun(underrun), .end_of_image(end_of_image)
    );

    function automatic [7:0] crc8_byte(input [7:0] crc_in, input [7:0] data);
        reg [7:0] c;
        begin
            c = crc_in ^ data;
            for (integer i = 0; i < 8; i = i + 1)
                c = c[7] ? ((c << 1) ^ 8'h07) : (c << 1);
            return c;
        end
    endfunction

    task automatic send_raw_byte(input [7:0] b);
        @(negedge clk);
        while (!rx_ready) @(negedge clk);
        rx_valid = 1'b1;
        rx_data = b;
        @(negedge clk);
        rx_valid = 1'b0;
    endtask

    task automatic send_frame(input [7:0] msg_type, input [7:0] payload [0:255],
                              input integer len, input bit corrupt_crc = 1'b0);
        reg [7:0] crc;
        begin
            crc = 8'h00;
            send_raw_byte(8'hCA);
            send_raw_byte(8'h01); crc = crc8_byte(crc, 8'h01);
            send_raw_byte(msg_type); crc = crc8_byte(crc, msg_type);
            send_raw_byte(8'h00); crc = crc8_byte(crc, 8'h00);
            send_raw_byte(len[7:0]); crc = crc8_byte(crc, len[7:0]);
            send_raw_byte(len[15:8]); crc = crc8_byte(crc, len[15:8]);
            for (integer i = 0; i < len; i = i + 1) begin
                send_raw_byte(payload[i]);
                crc = crc8_byte(crc, payload[i]);
            end
            send_raw_byte(corrupt_crc ? (crc ^ 8'hFF) : crc);
        end
    endtask

    task automatic recv_frame(output [7:0] msg_type, output [7:0] payload [0:255],
                              output integer len);
        reg [7:0] hdr [0:5];
        reg [7:0] crc, b;
        integer guard;
        begin
            guard = 0;
            b = 8'h00;
            while (b != 8'hCA) begin
                @(posedge clk);
                if (tx_valid && tx_ready) b = tx_data;
                guard = guard + 1;
                if (guard > 5000) $fatal(1, "timeout waiting for TX magic");
            end
            crc = 8'h00;
            for (integer i = 1; i < 6; i = i + 1) begin
                @(posedge clk);
                while (!(tx_valid && tx_ready)) @(posedge clk);
                hdr[i] = tx_data;
                crc = crc8_byte(crc, hdr[i]);
            end
            msg_type = hdr[2];
            len = hdr[4] | (hdr[5] << 8);
            for (integer i = 0; i < len; i = i + 1) begin
                @(posedge clk);
                while (!(tx_valid && tx_ready)) @(posedge clk);
                payload[i] = tx_data;
                crc = crc8_byte(crc, tx_data);
            end
            @(posedge clk);
            while (!(tx_valid && tx_ready)) @(posedge clk);
            if (tx_data !== crc)
                $fatal(1, "FPGA TX frame CRC mismatch: got %02x expected %02x", tx_data, crc);
        end
    endtask

    reg [7:0] tx_payload [0:255];
    reg [7:0] rx_payload [0:255];
    reg [7:0] msg_type;
    integer rx_len;

    task automatic expect_ack(input [7:0] status, input bit is_mounted, input [31:0] size);
        begin
            recv_frame(msg_type, rx_payload, rx_len);
            if (msg_type !== 8'h12 || rx_len !== 6 || rx_payload[0] !== status ||
                rx_payload[1] !== {7'd0, is_mounted} ||
                {rx_payload[5], rx_payload[4], rx_payload[3], rx_payload[2]} !== size) begin
                $display("FAIL: MOUNT_ACK got type=%02x len=%0d status=%0d mounted=%0d size=%0d",
                         msg_type, rx_len, rx_payload[0], rx_payload[1],
                         {rx_payload[5], rx_payload[4], rx_payload[3], rx_payload[2]});
                $fatal(1);
            end
        end
    endtask

    task automatic mount_image(input [31:0] size, input bit rewind_on_mount);
        begin
            tx_payload[0] = size[7:0];
            tx_payload[1] = size[15:8];
            tx_payload[2] = size[23:16];
            tx_payload[3] = size[31:24];
            tx_payload[4] = {7'd0, rewind_on_mount};
            tx_payload[5] = 8'd4;
            tx_payload[6] = "T";
            tx_payload[7] = "E";
            tx_payload[8] = "S";
            tx_payload[9] = "T";
            send_frame(8'h10, tx_payload, 10);
            expect_ack((size == 0) ? 8'd2 : (size > 64) ? 8'd1 : 8'd0, 1'b0, size);
        end
    endtask

    task automatic send_chunk(input [31:0] offset, input [7:0] base, input integer count);
        begin
            tx_payload[0] = offset[7:0];
            tx_payload[1] = offset[15:8];
            tx_payload[2] = offset[23:16];
            tx_payload[3] = offset[31:24];
            tx_payload[4] = count[7:0];
            for (integer i = 0; i < count; i = i + 1)
                tx_payload[5 + i] = base + i[7:0];
            send_frame(8'h13, tx_payload, 5 + count);
        end
    endtask

    task automatic expect_clocks(input integer actual, input integer expected, input string label);
        if (actual != expected) begin
            $display("FAIL @ %0t: %s got %0d clocks, expected %0d", $time, label, actual, expected);
            $fatal(1);
        end
    endtask

    task automatic wait_clocks(input integer n);
        repeat (n) @(posedge clk);
    endtask

    task automatic check_bit(input bit expected_bit, inout time rise_time, input string label);
        time fall_time, next_rise;
        integer expected_half;
        @(negedge cassette_in);
        fall_time = $time;
        expected_half = expected_bit ? ONE_HALF : ZERO_HALF;
        expect_clocks((fall_time - rise_time) / CLK_PERIOD, expected_half, {label, " high"});
        @(posedge cassette_in);
        next_rise = $time;
        expect_clocks((next_rise - fall_time) / CLK_PERIOD, expected_half, {label, " low"});
        rise_time = next_rise;
    endtask

    task automatic check_byte(input [7:0] expected_byte, inout time rise_time, input string label);
        for (integer b = 0; b < 8; b = b + 1)
            check_bit(((expected_byte >> b) & 1'b1), rise_time, $sformatf("%s bit %0d", label, b));
    endtask

    time rise_time;

    task automatic test_motor_pause_rewind_eject;
        integer k, paused_remaining, before_pause;
        time t_pause, t_resume;
        begin
            // Mounted image is [0xA5, 0x3C, 0x00], with rewind_on_mount=1.
            @(negedge clk);
            motor_on = 1'b1;
            @(posedge cassette_in);
            rise_time = $time;

            // Pause during bit 0 high phase (0xA5 bit 0 = '1', ONE_HALF clocks).
            wait_clocks(1000);
            @(negedge clk);
            t_pause = $time;
            motor_on = 1'b0;
            #1;
            if (cassette_in !== 1'b0) begin
                $display("FAIL: cassette_in must drop immediately when motor stops");
                $fatal(1);
            end
            wait_clocks(2000);
            if (byte_position !== 17'd0 || end_of_image !== 1'b0) begin
                $display("FAIL: motor-off pause moved tape or set EOI (pos=%0d eoi=%b)",
                         byte_position, end_of_image);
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

            for (k = 1; k < 8; k = k + 1)
                check_bit(((8'hA5 >> k) & 1'b1), rise_time,
                          $sformatf("post-pause byte 0 bit %0d", k));
            if (byte_position !== 17'd1) begin
                $display("FAIL: byte_position=%0d expected 1 at byte 1 start", byte_position);
                $fatal(1);
            end
            check_byte(8'h3C, rise_time, "byte 1");
            if (byte_position !== 17'd2) begin
                $display("FAIL: byte_position=%0d expected 2 at byte 2 start", byte_position);
                $fatal(1);
            end
            $display("PASS: transport->buffer->playback preserved waveform across motor pause");

            // Stop motor, issue REWIND frame, and confirm replay starts at byte 0.
            @(negedge clk);
            motor_on = 1'b0;
            wait_clocks(4);
            if (cassette_in !== 1'b0) $fatal(1, "cassette_in must be low while motor off");
            send_frame(8'h14, tx_payload, 0);
            recv_frame(msg_type, rx_payload, rx_len);
            if (msg_type !== 8'h16 || rx_len !== 9)
                $fatal(1, "REWIND did not return STATUS frame");
            if (end_of_image !== 1'b0 || byte_position !== 17'd0)
                $fatal(1, "REWIND frame did not reset EOI/position (eoi=%b pos=%0d)",
                       end_of_image, byte_position);
            @(negedge clk);
            motor_on = 1'b1;
            @(posedge cassette_in);
            rise_time = $time;
            check_byte(8'hA5, rise_time, "replayed byte 0");
            if (byte_position !== 17'd1) begin
                $display("FAIL: replay byte_position=%0d expected 1 at byte 1 start", byte_position);
                $fatal(1);
            end
            $display("PASS: REWIND frame restarted mounted image at byte 0");

            // Stop motor, eject through the transport, and verify clean unmount/player reset.
            @(negedge clk);
            motor_on = 1'b0;
            wait_clocks(4);
            send_frame(8'h11, tx_payload, 0);
            expect_ack(8'd0, 1'b0, 32'd0);
            wait_clocks(4);
            if (mounted || image_size !== 17'd0 || intake_error || cassette_in !== 1'b0 ||
                byte_position !== 17'd0 || end_of_image !== 1'b0 || playing || underrun) begin
                $display("FAIL: eject state mounted=%b size=%0d err=%b in=%b pos=%0d eoi=%b",
                         mounted, image_size, intake_error, cassette_in, byte_position, end_of_image);
                $fatal(1);
            end
            $display("PASS: EJECT frame unmounted image and reset playback state");
        end
    endtask

    initial begin
        repeat (5) @(negedge clk);
        reset_n = 1'b1;
        $display("reset released @ %0t", $time);

        mount_image(32'd3, 1'b1);
        send_chunk(32'd0, 8'hA5, 1);
        send_chunk(32'd1, 8'h3C, 1);
        send_chunk(32'd2, 8'h00, 1);
        expect_ack(8'd0, 1'b1, 32'd3);
        if (!mounted || image_size !== 17'd3 || intake_error)
            $fatal(1, "integration image did not mount cleanly");
        $display("PASS: transport stream mounted 3-byte image into buffer");

        test_motor_pause_rewind_eject();

        $display("ALL tb_coco_cas_integration TESTS PASSED");
        $finish;
    end

    initial begin
        #200_000_000;
        $display("FAIL: tb_coco_cas_integration global timeout @ %0t (pos=%0d req=%b)",
                 $time, byte_position, byte_request);
        $fatal(1);
    end
endmodule
