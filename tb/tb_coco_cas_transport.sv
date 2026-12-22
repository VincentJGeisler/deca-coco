`timescale 1ns / 1ps

module tb_coco_cas_transport;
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
    reg tx_ready = 1'b0;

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

    // Random TX backpressure (~25% stall).
    reg [31:0] rng = 32'hCA5C_1234;
    always @(posedge clk) begin
        rng <= {rng[30:0], rng[31] ^ rng[21] ^ rng[1] ^ rng[0]};
        tx_ready <= (rng[3:0] >= 4'd4);
    end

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
        if (($urandom % 4) == 0)
            @(negedge clk);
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
                         msg_type, rx_len, rx_payload[0], rx_payload[1], {rx_payload[5], rx_payload[4], rx_payload[3], rx_payload[2]});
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

    task automatic check_bit(input bit expected_bit, inout time rise_time, input bit final_bit = 1'b0);
        time fall_time, next_rise;
        integer expected_half;
        @(negedge cassette_in);
        fall_time = $time;
        expected_half = expected_bit ? ONE_HALF : ZERO_HALF;
        if ((fall_time - rise_time) / CLK_PERIOD != expected_half) begin
            $display("FAIL: transport playback bit width mismatch");
            $fatal(1);
        end
        if (final_bit) begin
            repeat (expected_half + 4) @(negedge clk);
            if (cassette_in !== 1'b0 || end_of_image !== 1'b1) begin
                $display("FAIL: transport playback did not end with silence and EOI");
                $fatal(1);
            end
            return;
        end
        @(posedge cassette_in);
        next_rise = $time;
        if ((next_rise - fall_time) / CLK_PERIOD != expected_half) begin
            $display("FAIL: transport playback bit width mismatch");
            $fatal(1);
        end
        rise_time = next_rise;
    endtask

    time rise_time;
    initial begin
        repeat (5) @(negedge clk);
        reset_n = 1'b1;
        $display("reset released @ %0t", $time);

        // 1. HELLO and PING.
        tx_payload[0] = 8'h00;
        send_frame(8'h01, tx_payload, 0);
        $display("HELLO frame sent @ %0t", $time);
        recv_frame(msg_type, rx_payload, rx_len);
        $display("HELLO reply type=%02x len=%0d @ %0t", msg_type, rx_len, $time);
        tx_payload[0] = 8'h00;
        send_frame(8'h01, tx_payload, 0);
        recv_frame(msg_type, rx_payload, rx_len);
        if (msg_type !== 8'h01 || {rx_payload[3], rx_payload[2], rx_payload[1], rx_payload[0]} !== 32'd64) begin
            $display("FAIL: HELLO did not report 64-byte buffer");
            $fatal(1);
        end
        send_frame(8'h02, tx_payload, 0);
        recv_frame(msg_type, rx_payload, rx_len);
        if (msg_type !== 8'h02 || rx_len !== 0) $fatal(1, "PING failed");
        $display("PASS: transport HELLO and PING");

        // 2. Mount 6-byte image in two chunks (4 + 2), auto-rewind on completion, play back.
        mount_image(32'd6, 1'b1);
        send_chunk(32'd0, 8'h10, 4);
        repeat (20) @(negedge clk);
        if (mounted) $fatal(1, "image mounted before final chunk");
        send_chunk(32'd4, 8'h14, 2);
        expect_ack(8'd0, 1'b1, 32'd6);
        if (!mounted || image_size !== 17'd6)
            $fatal(1, "mount did not complete");
        @(negedge clk);
        motor_on = 1'b1;
        @(posedge cassette_in);
        rise_time = $time;
        for (integer i = 0; i < 6; i = i + 1)
            for (integer b = 0; b < 8; b = b + 1)
                check_bit(((8'h10 + i) >> b) & 1'b1, rise_time, i == 5 && b == 7);
        @(negedge clk);
        motor_on = 1'b0;
        if (end_of_image !== 1'b1) $fatal(1, "expected EOI after transport playback");
        $display("PASS: chunked CAS_DATA intake mounts and plays exact waveform");

        // 3. Explicit REWIND frame restarts the mounted image.
        send_frame(8'h14, tx_payload, 0);
        recv_frame(msg_type, rx_payload, rx_len);
        if (msg_type !== 8'h16 || end_of_image !== 1'b0 || byte_position !== 17'd0)
            $fatal(1, "REWIND frame did not reset EOI/position");
        $display("PASS: explicit REWIND frame resets position and EOI");

        // 4. Wrong stream offset is NACKed during an active mount, which then completes.
        mount_image(32'd6, 1'b0);
        send_chunk(32'd0, 8'h10, 4);
        send_chunk(32'd99, 8'h00, 1);
        recv_frame(msg_type, rx_payload, rx_len);
        if (msg_type !== 8'h22 || rx_payload[0] !== 8'h03 ||
            {rx_payload[5], rx_payload[4], rx_payload[3], rx_payload[2]} !== 32'd4)
            $fatal(1, "expected ERR_OFFSET NACK with expected=4");
        if (intake_error) $fatal(1, "NACK must not set intake_error");
        send_chunk(32'd4, 8'h14, 2);
        expect_ack(8'd0, 1'b1, 32'd6);
        $display("PASS: out-of-order CAS_DATA rejected with offset NACK and mount completes");

        // 5. EJECT unmounts cleanly; a bad-CRC data frame is rejected before writing.
        send_frame(8'h11, tx_payload, 0);
        expect_ack(8'd0, 1'b0, 32'd0);
        if (mounted || image_size !== 17'd0) $fatal(1, "EJECT did not unmount");
        mount_image(32'd4, 1'b0);
        tx_payload[0] = 8'h00; tx_payload[1] = 0; tx_payload[2] = 0; tx_payload[3] = 0;
        tx_payload[4] = 8'd1; tx_payload[5] = 8'hEE;
        send_frame(8'h13, tx_payload, 6, 1'b1);
        recv_frame(msg_type, rx_payload, rx_len);
        if (msg_type !== 8'h7F || bad_crc_count !== 16'd1 || intake_error || mounted)
            $fatal(1, "bad CRC frame must raise ERROR without mounting or corrupting buffer");
        $display("PASS: EJECT and bad-CRC frame rejection");

        // 6. Oversize and zero-length mounts rejected.
        mount_image(32'd65, 1'b0);
        mount_image(32'd0, 1'b0);
        $display("PASS: oversize and zero-length MOUNT rejected");

        $display("ALL tb_coco_cas_transport TESTS PASSED");
        $finish;
    end

    initial begin
        #100_000_000;
        $display("FAIL: tb_coco_cas_transport global timeout @ %0t", $time);
        $fatal(1);
    end
endmodule
