`timescale 1ns/1ps

// Narrow divider regression for coco_native defaults CPU_DIV_SLOW=56, CPU_DIV_FAST=28.
// Verifies enable interval, commit relative phase, derived counter width, reset,
// and cpu_fast switch at a known divider boundary (div_cnt wraps to 0).
module tb_native_divider_regression;
    reg clk = 1'b0;
    always #10 clk = ~clk;

    reg reset_n = 1'b0;
    reg ps2_clk = 1'b1;
    reg ps2_dat = 1'b1;
    reg [16:0] vid_addr = 17'd0;
    wire [7:0] vid_data;
    wire coco1_mode, grmode, gime_blink;
    wire coco_hsync_n = 1'b1, coco_vsync_n = 1'b1;
    wire [3:0] hres;
    wire [1:0] cres;
    wire [2:0] lpr, sam_mode;
    wire [5:0] border_color;
    wire [95:0] palette_flat;
    wire [16:0] screen_start;
    wire [3:0] vert_fine_scrl;
    wire [6:0] hor_offset, sam_offset;
    wire hven;
    wire [7:0] vdg_pins;
    wire cas_motor;
    wire [31:0] fdc_sd_lba;
    wire [5:0] fdc_sd_blk_cnt;
    wire fdc_sd_rd, fdc_sd_wr;
    wire [7:0] fdc_sd_buff_din;
    wire fdc_motor_on, fdc_intrq, fdc_drq;
    wire [15:0] dbg_cpu_addr;
    wire [7:0] dbg_cpu_data;
    wire dbg_booted;

    // Defaults intentionally NOT overridden: verifies CPU_DIV_SLOW=56/FAST=28.
    coco_native #(
        .COCO3_MIF("roms/coco3.mif"),
        .SERIAL_BRIDGE_ENABLE(0)
    ) dut (
        .clk(clk), .reset_n(reset_n), .coco2_select(1'b0),
        .ps2_clk(ps2_clk), .ps2_data(ps2_dat),
        .vid_addr(vid_addr), .vid_data(vid_data),
        .coco1_mode(coco1_mode), .grmode(grmode), .hres(hres), .cres(cres), .lpr(lpr),
        .border_color(border_color), .palette_flat(palette_flat),
        .screen_start(screen_start), .vert_fine_scrl(vert_fine_scrl),
        .hven(hven), .hor_offset(hor_offset),
        .sam_offset(sam_offset), .sam_mode(sam_mode), .gime_blink(gime_blink),
        .vdg_pins(vdg_pins),
        .coco_hsync_n(coco_hsync_n), .coco_vsync_n(coco_vsync_n),
        .cas_motor(cas_motor), .cas_data(1'b0),
        .fdc_enable(1'b0), .fdc_img_mounted(1'b0), .fdc_img_readonly(1'b1),
        .fdc_img_size(64'd0), .fdc_sd_ack(1'b0), .fdc_sd_error(2'b0),
        .fdc_sd_buff_addr(9'd0), .fdc_sd_buff_dout(8'h00), .fdc_sd_buff_wr(1'b0),
        .fdc_motor_on(fdc_motor_on), .fdc_intrq(fdc_intrq), .fdc_drq(fdc_drq),
        .dbg_cpu_addr(dbg_cpu_addr), .dbg_cpu_data(dbg_cpu_data), .dbg_booted(dbg_booted)
    );

    task automatic check_mode(input integer exp_div, input string label, input integer cycles);
        integer i;
        begin
            if (dut.div_last !== exp_div - 1 || dut.div_commit !== exp_div - 2) begin
                $display("FAIL: %s div_last=%0d div_commit=%0d expected %0d/%0d",
                         label, dut.div_last, dut.div_commit, exp_div - 1, exp_div - 2);
                $finish;
            end
            for (i = 0; i < cycles; i = i + 1) begin
                @(posedge clk);
                if (dut.div_cnt !== (i % exp_div)) begin
                    $display("FAIL: %s cycle=%0d div_cnt=%0d expected=%0d",
                             label, i, dut.div_cnt, i % exp_div);
                    $finish;
                end
                if (dut.bus_commit !== ((i % exp_div) == (exp_div - 2))) begin
                    $display("FAIL: %s cycle=%0d bus_commit=%b div_cnt=%0d",
                             label, i, dut.bus_commit, dut.div_cnt);
                    $finish;
                end
                if (dut.cpu_ce !== ((i % exp_div) == (exp_div - 1))) begin
                    $display("FAIL: %s cycle=%0d cpu_ce=%b div_cnt=%0d",
                             label, i, dut.cpu_ce, dut.div_cnt);
                    $finish;
                end
            end
        end
    endtask

    initial begin
        repeat (5) @(posedge clk);
        if (dut.div_cnt !== 0) begin
            $display("FAIL: reset did not hold div_cnt=0 (%0d)", dut.div_cnt);
            $finish;
        end
        @(negedge clk);
        reset_n = 1'b1;
        // First posedge is div_cnt 0, then 1..55; check slow default.
        check_mode(56, "slow_default", 56 * 2 + 5);
        #1;
        if (dut.div_cnt !== 5) begin
            $display("FAIL: slow check ended at unexpected div_cnt=%0d", dut.div_cnt);
            $finish;
        end

        // Advance to the next wrap boundary and switch fast only at div_cnt==0.
        while (dut.div_cnt !== 0) @(negedge clk);
        force dut.cpu_fast = 1'b1;
        #1;
        check_mode(28, "fast_boundary_switch", 28 * 2 + 3);
        #1;
        if (dut.div_cnt !== 3) begin
            $display("FAIL: fast check ended at unexpected div_cnt=%0d", dut.div_cnt);
            $finish;
        end
        while (dut.div_cnt !== 0) @(negedge clk);
        release dut.cpu_fast;
        #1;
        check_mode(56, "slow_boundary_return", 56 + 4);
        #1;
        if (dut.div_cnt !== 4) begin
            $display("FAIL: slow return ended at unexpected div_cnt=%0d", dut.div_cnt);
            $finish;
        end
        // Reset cleanly returns divider to zero; release at 0 starts slow again.
        @(negedge clk);
        reset_n = 1'b0;
        repeat (2) @(posedge clk);
        if (dut.div_cnt !== 0 || dut.bus_commit !== 1'b0) begin
            $display("FAIL: reset divider state cnt=%0d commit=%b", dut.div_cnt, dut.bus_commit);
            $finish;
        end
        @(negedge clk);
        reset_n = 1'b1;
        check_mode(56, "slow_after_reset", 56 + 2);
        $display("DIVIDER_REGRESSION_PASS slow_div=56 fast_div=28 commit_offset=2 width=%0d", $bits(dut.div_cnt));
        $finish;
    end
endmodule
