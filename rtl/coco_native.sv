// Native CoCo 3 (and optional CoCo 2) stock-firmware computer core for DECA.
// Uses CoCo3_MiSTer's cpu09l_128a (negedge-clk 6809) with an explicit 50 MHz
// bus phase schedule so synchronous M9K RAM/ROM reads settle before commit.
module coco_native #(
    parameter integer CLK_HZ = 50_000_000,
    parameter integer CPU_DIV_SLOW = 56,  // 50 MHz / 56 = 0.893 MHz E clock (CoCo 3 slow)
    parameter integer CPU_DIV_FAST = 28,  // 50 MHz / 28 = 1.786 MHz E clock (CoCo 3 fast)
    parameter GENERATE_COCO2 = 0,
    parameter DISK_ROM_ENABLE = 0,
    parameter SERIAL_BRIDGE_ENABLE = 1,
    parameter COCO3_MIF = "../roms/coco3.mif",
    parameter EXTBAS_MIF = "../roms/extbas11.mif",
    parameter BAS12_MIF = "../roms/bas12.mif",
    parameter DISKBAS_MIF = "../roms/diskbas.mif"
) (
    input  wire        clk,
    input  wire        reset_n,
    input  wire        coco2_select,
    input  wire        ps2_clk,
    input  wire        ps2_data,
    input  wire [16:0] vid_addr,
    output wire [7:0]  vid_data,
    output wire        coco1_mode,
    output wire        grmode,
    output wire [3:0]  hres,
    output wire [1:0]  cres,
    output wire [2:0]  lpr,
    output wire [5:0]  border_color,
    output wire [95:0] palette_flat,
    output wire [16:0] screen_start,
    output wire [3:0]  vert_fine_scrl,
    output wire        hven,
    output wire [6:0]  hor_offset,
    output wire [6:0]  sam_offset,
    output wire [2:0]  sam_mode,
    output wire        gime_blink,
    output wire [7:0]  vdg_pins,
    input  wire        coco_hsync_n,
    input  wire        coco_vsync_n,

    // Guest cassette interface (for coco_cas_playback)
    output wire        cas_motor,
    input  wire        cas_data,

    // Guest floppy interface (native-DSK coco_fdc + MiSTer 512-byte block convention)
    input  wire        fdc_enable,
    input  wire        fdc_img_mounted,
    input  wire        fdc_img_readonly,
    input  wire [63:0] fdc_img_size,
    output wire [31:0] fdc_sd_lba,
    output wire [5:0]  fdc_sd_blk_cnt,
    output wire        fdc_sd_rd,
    output wire        fdc_sd_wr,
    input  wire        fdc_sd_ack,
    input  wire [1:0]  fdc_sd_error,
    input  wire [8:0]  fdc_sd_buff_addr,
    input  wire [7:0]  fdc_sd_buff_dout,
    output wire [7:0]  fdc_sd_buff_din,
    input  wire        fdc_sd_buff_wr,
    output wire        fdc_motor_on,
    output wire        fdc_intrq,
    output wire        fdc_drq,

    // Debug / status
    output wire [15:0] dbg_cpu_addr,
    output wire [7:0]  dbg_cpu_data,
    output wire        dbg_booted
);
    // ------------------------------------------------------------------------
    // CPU clock-enable schedule (aligned to cpu09's negedge-clk state update)
    // ------------------------------------------------------------------------
    // Synchronous RAM/ROM read data is valid in phase 1 after bus_addr capture;
    // commit is at DIV-2 and cpu_ce at DIV-1, so DIV>=3 is required.
    localparam integer MAX_CPU_DIV = (CPU_DIV_SLOW > CPU_DIV_FAST) ? CPU_DIV_SLOW : CPU_DIV_FAST;
    localparam integer DIV_WIDTH = (MAX_CPU_DIV > 1) ? $clog2(MAX_CPU_DIV) : 1;
    initial begin
        if (CPU_DIV_SLOW < 3 || CPU_DIV_FAST < 3)
            $error("coco_native: CPU_DIV_SLOW and CPU_DIV_FAST must be >= 3 for synchronous RAM/ROM phase timing");
    end

    wire cpu_fast;
    wire [DIV_WIDTH-1:0] div_last = cpu_fast ? CPU_DIV_FAST - 1 : CPU_DIV_SLOW - 1;
    wire [DIV_WIDTH-1:0] div_commit = cpu_fast ? CPU_DIV_FAST - 2 : CPU_DIV_SLOW - 2;
    reg [DIV_WIDTH-1:0] div_cnt = {DIV_WIDTH{1'b0}};
    wire bus_commit = reset_n && (div_cnt == div_commit);
    wire cpu_ce = (div_cnt == div_last);

    always @(posedge clk) begin
        if (!reset_n)
            div_cnt <= {DIV_WIDTH{1'b0}};
        else if (cpu_ce)
            div_cnt <= {DIV_WIDTH{1'b0}};
        else
            div_cnt <= div_cnt + 1'b1;
    end

    // 894 kHz enable for GIME constant-rate timer (50 MHz / 56)
    reg [5:0] tmr_div = 6'd0;
    wire clk_894k_en = (tmr_div == 6'd55);
    always @(posedge clk) begin
        if (!reset_n)
            tmr_div <= 6'd0;
        else if (clk_894k_en)
            tmr_div <= 6'd0;
        else
            tmr_div <= tmr_div + 1'b1;
    end

    // ------------------------------------------------------------------------
    // CPU (CoCo3_MiSTer John Kent cpu09)
    // ------------------------------------------------------------------------
    wire [15:0] cpu_addr;
    wire [7:0] cpu_data_out;
    reg  [7:0] cpu_rdata = 8'hFF;
    wire cpu_rw, cpu_vma;
    wire cpu_opfetch;
    wire cpu_irq_n, cpu_firq_n;
    wire fdc_nmi, fdc_halt;
    wire kbd_reset;
    reg booted = 1'b0;

    cpu09 cpu (
        .clk(clk),
        .rst(!reset_n || kbd_reset),
        .vma(cpu_vma),
        .lic_out(),
        .ifetch(),
        .opfetch(cpu_opfetch),
        .ba(),
        .bs(),
        .addr(cpu_addr),
        .rw(cpu_rw),
        .data_out(cpu_data_out),
        .data_in(cpu_rdata),
        .irq(!cpu_irq_n),
        .firq(!cpu_firq_n),
        .nmi(fdc_nmi),
        .halt(fdc_halt),
        .hold(!cpu_ce)
    );

    // Register the CPU bus at the end of the CPU cycle (posedge before div_cnt wraps).
    // All peripherals and RAM/ROM decode run posedge-to-posedge from these registers.
    reg [15:0] bus_addr = 16'hFFFE;
    reg [7:0] bus_wdata = 8'h00;
    reg bus_rw = 1'b1;
    reg bus_vma = 1'b0;

    always @(posedge clk) begin
        if (!reset_n) begin
            bus_addr <= 16'hFFFE;
            bus_wdata <= 8'h00;
            bus_rw <= 1'b1;
            bus_vma <= 1'b0;
            booted <= 1'b0;
        end else begin
            if (div_cnt == div_last) begin
                bus_addr <= cpu_addr;
                bus_wdata <= cpu_data_out;
                bus_rw <= cpu_rw;
                bus_vma <= cpu_vma;
            end
            if (bus_vma && bus_addr >= 16'h8000)
                booted <= 1'b1;
        end
    end

    assign dbg_cpu_addr = bus_addr;
    assign dbg_cpu_data = cpu_rdata;
    assign dbg_booted = booted;

    // ------------------------------------------------------------------------
    // Memory map: 128 KiB M9K RAM + CoCo 3 ROM (+ optional CoCo 2 / Disk ROMs)
    // ------------------------------------------------------------------------
    wire [16:0] ram_addr;
    wire ram_sel, rom32_sel, rom16_sel, ext_rom_sel, coco2_ext_sel, coco2_bas_sel, disk_rom_sel;
    wire [14:0] rom32_addr;
    wire [7:0] ram_q, rom32_q;
    wire [7:0] coco2_ext_q = 8'hFF;
    wire [7:0] coco2_bas_q = 8'hFF;
    wire [7:0] disk_q = 8'hFF;

    wire cpu_ram_sel = ram_sel && (GENERATE_COCO2 ? 1'b1 : !coco2_select);
    wire ram_we = bus_commit && bus_vma && !bus_rw && cpu_ram_sel;

    altsyncram #(
        .operation_mode("BIDIR_DUAL_PORT"), .width_a(8), .widthad_a(17),
        .numwords_a(131072), .outdata_reg_a("UNREGISTERED"),
        .width_b(8), .widthad_b(17), .numwords_b(131072),
        .address_reg_b("CLOCK0"), .outdata_reg_b("UNREGISTERED"),
        .indata_reg_b("CLOCK0"), .wrcontrol_wraddress_reg_b("CLOCK0"),
        .width_byteena_a(1), .width_byteena_b(1), .ram_block_type("M9K"),
        .read_during_write_mode_mixed_ports("DONT_CARE"),
        .intended_device_family("MAX 10"), .power_up_uninitialized("FALSE")
    ) ram (
        .clock0(clk), .address_a(ram_addr), .data_a(bus_wdata),
        .wren_a(ram_we), .q_a(ram_q),
        .address_b(vid_addr), .data_b(8'h00), .wren_b(1'b0), .q_b(vid_data)
    );

    altsyncram #(
        .operation_mode("ROM"), .width_a(8), .widthad_a(15),
        .numwords_a(32768), .outdata_reg_a("UNREGISTERED"),
        .ram_block_type("M9K"), .intended_device_family("MAX 10"),
        .init_file(COCO3_MIF)
    ) coco3_rom (
        .clock0(clk), .address_a(rom32_addr),
        .data_a(8'h00), .wren_a(1'b0), .q_a(rom32_q)
    );

    generate
        if (GENERATE_COCO2) begin : g_coco2_roms
            altsyncram #(
                .operation_mode("ROM"), .width_a(8), .widthad_a(13),
                .numwords_a(8192), .outdata_reg_a("UNREGISTERED"),
                .ram_block_type("M9K"), .intended_device_family("MAX 10"),
                .init_file(EXTBAS_MIF)
            ) extbas_rom (
                .clock0(clk), .address_a(bus_addr[12:0]),
                .data_a(8'h00), .wren_a(1'b0), .q_a(coco2_ext_q)
            );
            altsyncram #(
                .operation_mode("ROM"), .width_a(8), .widthad_a(13),
                .numwords_a(8192), .outdata_reg_a("UNREGISTERED"),
                .ram_block_type("M9K"), .intended_device_family("MAX 10"),
                .init_file(BAS12_MIF)
            ) bas_rom (
                .clock0(clk), .address_a(bus_addr[12:0]),
                .data_a(8'h00), .wren_a(1'b0), .q_a(coco2_bas_q)
            );
        end
        if (DISK_ROM_ENABLE) begin : g_disk_rom
            altsyncram #(
                .operation_mode("ROM"), .width_a(8), .widthad_a(13),
                .numwords_a(8192), .outdata_reg_a("UNREGISTERED"),
                .ram_block_type("M9K"), .intended_device_family("MAX 10"),
                .init_file(DISKBAS_MIF)
            ) diskbas_rom (
                .clock0(clk), .address_a(bus_addr[12:0]),
                .data_a(8'h00), .wren_a(1'b0), .q_a(disk_q)
            );
        end
    endgenerate

    // ------------------------------------------------------------------------
    // Keyboard, PIA0/PIA1, GIME/SAM, FDC
    // ------------------------------------------------------------------------
    wire [72:0] keys;
    wire kbd_shift, kbd_shift_ovr;
    wire ser_kb_ready, ser_kb_valid;
    wire [7:0] ser_kb_char;
    wire [5:0] dac;
    wire joy_cmp = (dac <= 6'd32);
    wire pia_irq_n, pia_firq_n;
    wire pia_hs_pol, pia_vs_pol;

    coco_keyboard #(.CLK_HZ(CLK_HZ)) keyboard (
        .clk(clk), .reset_n(reset_n),
        .ps2_clk(ps2_clk), .ps2_data(ps2_data),
        .ser_valid(ser_kb_valid), .ser_char(ser_kb_char),
        .ser_ready(ser_kb_ready),
        .keys(keys), .shift(kbd_shift), .shift_override(kbd_shift_ovr),
        .kbd_reset(kbd_reset)
    );

    wire key_any = (keys != 73'd0);
    wire [7:0] pia_rdata, gime_rdata, fdc_rdata;
    wire pia_sel, gime_sel;
    wire sound_en, snd_bit, rs232_out;

    coco_pia pia (
        .clk(clk), .reset_n(reset_n), .bus_commit(bus_commit),
        .addr(bus_addr), .rw(bus_rw), .data_in(bus_wdata), .data_out(pia_rdata),
        .pia_sel(pia_sel),
        .keys(keys), .shift(kbd_shift), .shift_override(kbd_shift_ovr),
        .joy_cmp(joy_cmp), .hsync_n(coco_hsync_n), .vsync_n(coco_vsync_n),
        .cart_int_n(1'b1), .cas_data(cas_data),
        .irq_n(pia_irq_n), .firq_n(pia_firq_n),
        .cas_motor(cas_motor), .vdg_pins(vdg_pins),
        .sound_en(sound_en), .dac(dac), .snd_bit(snd_bit), .rs232_out(rs232_out),
        .hsync_pol(pia_hs_pol), .vsync_pol(pia_vs_pol)
    );

    coco_gime gime (
        .clk(clk), .reset_n(reset_n), .bus_commit(bus_commit),
        .addr(bus_addr), .rw(bus_rw), .data_in(bus_wdata),
        .reg_data_out(gime_rdata), .reg_sel(gime_sel),
        .ram_addr(ram_addr), .ram_sel(ram_sel),
        .rom32_sel(rom32_sel), .rom16_sel(rom16_sel), .rom32_addr(rom32_addr), .ext_rom_sel(ext_rom_sel),
        .coco2_ext_sel(coco2_ext_sel), .coco2_bas_sel(coco2_bas_sel),
        .disk_rom_sel(disk_rom_sel),
        .coco1_mode(coco1_mode), .grmode(grmode), .hres(hres), .cres(cres), .lpr(lpr),
        .border_color(border_color), .palette_flat(palette_flat),
        .screen_start(screen_start), .vert_fine_scrl(vert_fine_scrl),
        .hven(hven), .hor_offset(hor_offset),
        .sam_offset(sam_offset), .sam_mode(sam_mode), .gime_blink(gime_blink),
        .hsync1_pol(pia_hs_pol), .vsync1_pol(pia_vs_pol),
        .key_any(key_any), .cart_int_n(1'b1),
        .hsync_n(coco_hsync_n), .vsync_n(coco_vsync_n), .clk_894k_en(clk_894k_en),
        .cpu_irq_n(cpu_irq_n), .cpu_firq_n(cpu_firq_n), .cpu_fast(cpu_fast),
        .pia_irq_n(pia_irq_n), .pia_firq_n(pia_firq_n)
    );

    wire fdc_cs = fdc_enable && (bus_addr[15:4] == 12'hFF4);
    coco_fdc fdc (
        .clk(clk), .reset_n(reset_n),
        .cs(fdc_cs), .addr(bus_addr[3:0]),
        .rd(bus_vma && bus_rw), .wr(bus_vma && !bus_rw),
        .din(bus_wdata), .dout(fdc_rdata), .dout_valid(),
        .halt(fdc_halt), .nmi(fdc_nmi),
        .img_mounted(fdc_img_mounted), .img_readonly(fdc_img_readonly), .img_size(fdc_img_size),
        .sd_lba(fdc_sd_lba), .sd_blk_cnt(fdc_sd_blk_cnt),
        .sd_rd(fdc_sd_rd), .sd_wr(fdc_sd_wr), .sd_ack(fdc_sd_ack), .sd_error(fdc_sd_error),
        .sd_buff_addr(fdc_sd_buff_addr), .sd_buff_dout(fdc_sd_buff_dout),
        .sd_buff_din(fdc_sd_buff_din), .sd_buff_wr(fdc_sd_buff_wr),
        .drive_ready(), .drive_wp(), .motor_on(fdc_motor_on),
        .intrq(fdc_intrq), .drq(fdc_drq)
    );

    // ------------------------------------------------------------------------
    // CPU read data mux (registered at bus_commit for cpu09's next negedge latch)
    // ------------------------------------------------------------------------
    reg [7:0] cpu_rdata_mux;
    always @* begin
        cpu_rdata_mux = 8'hFF;
        if (pia_sel)
            cpu_rdata_mux = pia_rdata;
        else if (fdc_cs)
            cpu_rdata_mux = fdc_rdata;
        else if (gime_sel)
            cpu_rdata_mux = gime_rdata;
        else if (GENERATE_COCO2 && coco2_select) begin
            if (coco2_bas_sel)
                cpu_rdata_mux = coco2_bas_q;
            else if (coco2_ext_sel)
                cpu_rdata_mux = coco2_ext_q;
            else if (disk_rom_sel && DISK_ROM_ENABLE)
                cpu_rdata_mux = disk_q;
            else if (ram_sel)
                cpu_rdata_mux = ram_q;
            else if (bus_addr[15:8] == 8'hFF)
                cpu_rdata_mux = 8'hFF;
        end else begin
            if (rom32_sel || rom16_sel)
                cpu_rdata_mux = rom32_q;
            else if (disk_rom_sel && DISK_ROM_ENABLE)
                cpu_rdata_mux = disk_q;
            else if (ram_sel)
                cpu_rdata_mux = ram_q;
            else if (bus_addr[15:8] == 8'hFF)
                cpu_rdata_mux = 8'hFF;
        end
    end

    always @(posedge clk) begin
        if (!reset_n)
            cpu_rdata <= 8'hFF;
        else if (bus_commit)
            cpu_rdata <= cpu_rdata_mux;
    end

    // ------------------------------------------------------------------------
    // Serial terminal bridge (JTAG key injection + text screen mirror)
    // ------------------------------------------------------------------------
    generate
        if (SERIAL_BRIDGE_ENABLE) begin : g_serial
            wire [16:0] mirror_base = coco1_mode ? {screen_start[16], sam_offset, screen_start[8:0]} : screen_start;
            wire mirror_2b = !coco1_mode && !grmode && hres[1];
            wire [7:0] mirror_row_bytes = coco1_mode ? 8'd32 :
                (!grmode ? ((hres[2:0] == 3'd0) ? 8'd32 :
                            (hres[2:0] == 3'd1) ? 8'd40 :
                            (hres[2:0] == 3'd2) ? 8'd64 : 8'd80) : 8'd32);
            coco_serial_bridge serial_bridge (
                .clk(clk), .reset_n(reset_n),
                .kb_ready(ser_kb_ready), .kb_valid(ser_kb_valid), .kb_char(ser_kb_char),
                .cpu_wr_commit(ram_we),
                .cpu_phys_addr(ram_addr), .cpu_wr_data(bus_wdata),
                .text_base(mirror_base), .text_bytes(mirror_row_bytes * 11'd25),
                .text_row_bytes(mirror_row_bytes), .text_two_byte(mirror_2b)
            );
        end else begin : g_no_serial
            assign ser_kb_ready = 1'b0;
            assign ser_kb_valid = 1'b0;
            assign ser_kb_char = 8'd0;
        end
    endgenerate
endmodule
