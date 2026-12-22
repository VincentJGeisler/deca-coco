`ifndef NATIVE_BOOT
`define NATIVE_BOOT 0
`endif
`ifndef GENERATE_COCO2
`define GENERATE_COCO2 0
`endif
`ifndef DISK_ROM_ENABLE
`define DISK_ROM_ENABLE 0
`endif

module deca_coco_top #(
    parameter NATIVE_BOOT_EN = `NATIVE_BOOT,
    parameter COCO2_ROMS = `GENERATE_COCO2,
    parameter DISK_ROMS = `DISK_ROM_ENABLE
) (
    input  wire        MAX10_CLK1_50,
    input  wire [1:0]  KEY,
    output wire [7:0]  LED,
    input  wire        UART_RXD,
    output wire        UART_TXD,
    inout  wire        PS2_KEYBOARD_CLK,
    inout  wire        PS2_KEYBOARD_DAT,
    output wire        HDMI_TX_CLK,
    output wire [23:0] HDMI_TX_D,
    output wire        HDMI_TX_DE,
    output wire        HDMI_TX_HS,
    output wire        HDMI_TX_VS,
    input  wire        HDMI_TX_INT,
    inout  wire        HDMI_I2C_SCL,
    inout  wire        HDMI_I2C_SDA
);
    reg [1:0] reset_sync = 2'b00;
    always @(posedge MAX10_CLK1_50 or negedge KEY[0]) begin
        if (!KEY[0])
            reset_sync <= 2'b00;
        else
            reset_sync <= {reset_sync[0], 1'b1};
    end
    wire reset_n = reset_sync[1];

    reg [24:0] heartbeat_counter = 25'd0;
    reg heartbeat = 1'b0;
    always @(posedge MAX10_CLK1_50) begin
        if (!reset_n) begin
            heartbeat_counter <= 25'd0;
            heartbeat <= 1'b0;
        end else if (heartbeat_counter == 25'd24999999) begin
            heartbeat_counter <= 25'd0;
            heartbeat <= ~heartbeat;
        end else begin
            heartbeat_counter <= heartbeat_counter + 1'b1;
        end
    end

    wire hdmi_configured;
    deca_hdmi_config hdmi_config (
        .clk(MAX10_CLK1_50), .reset_n(reset_n), .hdmi_int_n(HDMI_TX_INT),
        .scl(HDMI_I2C_SCL), .sda(HDMI_I2C_SDA), .configured(hdmi_configured)
    );

    generate
        if (!NATIVE_BOOT_EN) begin : g_serial_basic
            wire native_video;
            assign LED = {4'b1111, ~native_video, ~hdmi_configured, KEY[1], ~heartbeat};

            wire [15:0] video_address, sam;
            wire [7:0] video_data, vdg, video_char, console_data;
            wire [3:0] console_row;
            wire [4:0] console_column;
            wire video_ready, video_char_valid;
            coco_phase1 computer (
                .clk(MAX10_CLK1_50), .reset_n(reset_n), .video_address(video_address),
                .video_data(video_data), .sam(sam), .vdg(vdg), .native_video(native_video),
                .video_ready(video_ready), .video_char_valid(video_char_valid), .video_char(video_char)
            );
            coco_text_console console (
                .clk(MAX10_CLK1_50), .reset_n(reset_n), .char_valid(video_char_valid),
                .char_in(video_char), .ready(video_ready), .read_row(console_row),
                .read_column(console_column), .read_data(console_data)
            );
            coco_vdg_video video (
                .clk(MAX10_CLK1_50), .reset_n(reset_n), .sam(sam), .vdg(vdg),
                .native_video(native_video), .video_address(video_address), .video_data(video_data),
                .console_row(console_row), .console_column(console_column), .console_data(console_data),
                .pixel_clock(HDMI_TX_CLK), .rgb(HDMI_TX_D), .de(HDMI_TX_DE),
                .hs(HDMI_TX_HS), .vs(HDMI_TX_VS)
            );
            assign PS2_KEYBOARD_CLK = 1'bz;
            assign PS2_KEYBOARD_DAT = 1'bz;
        end else begin : g_native_boot
            wire native_video = 1'b1;
            wire coco1_mode, grmode, gime_blink, coco_hsync_n, coco_vsync_n;
            wire [3:0] hres;
            wire [1:0] cres;
            wire [2:0] lpr, sam_mode;
            wire [5:0] border_color;
            wire [95:0] palette_flat;
            wire [16:0] screen_start, vid_addr;
            wire [7:0] vid_data;
            wire [3:0] vert_fine_scrl;
            wire hven;
            wire [6:0] hor_offset, sam_offset;
            wire [7:0] vdg_pins;
            wire [15:0] dbg_cpu_addr;
            wire [7:0] dbg_cpu_data;
            wire dbg_booted;

            // ----------------------------------------------------------------
            // Internal cassette and disk interfaces use the FPGA fabric;
            // no additional board pins are required.
            // JTAG UART instance IDs are not fixed by source order (vendor
            // alt_jtag_atlantic uses SLD_AUTO_INSTANCE_INDEX=YES); enumerate the
            // actual console/CAS UART instances on hardware before host use.
            // ----------------------------------------------------------------
            wire cas_motor;
            wire cas_data;
            wire fdc_enable;
            wire fdc_img_mounted;
            wire fdc_img_readonly;
            wire [63:0] fdc_img_size;
            wire [31:0] fdc_sd_lba;
            wire [5:0] fdc_sd_blk_cnt;
            wire fdc_sd_rd, fdc_sd_wr;
            wire fdc_sd_ack;
            wire [1:0] fdc_sd_error;
            wire [8:0] fdc_sd_buff_addr;
            wire [7:0] fdc_sd_buff_dout;
            wire [7:0] fdc_sd_buff_din;
            wire fdc_sd_buff_wr;
            wire fdc_motor_on, fdc_intrq, fdc_drq;

`ifdef INCLUDE_DSK_TRANSPORT
            assign fdc_enable = 1'b1;
            wire [15:0] dsk_bad_crc;
            wire dsk_mounted_ready, dsk_link_active;
            coco_dsk_transport #(.CLOCK_HZ(50_000_000)) dsk_jtag (
                .clk(MAX10_CLK1_50), .reset_n(reset_n),
                .img_mounted(fdc_img_mounted), .img_readonly(fdc_img_readonly), .img_size(fdc_img_size),
                .sd_lba(fdc_sd_lba), .sd_blk_cnt(fdc_sd_blk_cnt),
                .sd_rd(fdc_sd_rd), .sd_wr(fdc_sd_wr), .sd_ack(fdc_sd_ack),
                .sd_buff_addr(fdc_sd_buff_addr), .sd_buff_dout(fdc_sd_buff_dout),
                .sd_buff_din(fdc_sd_buff_din), .sd_buff_wr(fdc_sd_buff_wr), .sd_error(fdc_sd_error),
                .bad_crc_count(dsk_bad_crc), .mounted_ready(dsk_mounted_ready), .host_link_active(dsk_link_active)
            );
`else
            assign fdc_enable = 1'b0;
            assign fdc_img_mounted = 1'b0;
            assign fdc_img_readonly = 1'b1;
            assign fdc_img_size = 64'd0;
            assign fdc_sd_ack = 1'b0;
            assign fdc_sd_error = 2'b00;
            assign fdc_sd_buff_addr = 9'd0;
            assign fdc_sd_buff_dout = 8'h00;
            assign fdc_sd_buff_wr = 1'b0;
`endif

`ifdef INCLUDE_CAS_PLAYBACK
            wire cas_eject, cas_rewind;
            wire cas_intake_start, cas_intake_valid, cas_intake_ready;
            wire cas_intake_done, cas_intake_busy, cas_intake_error, cas_mounted;
            wire [16:0] cas_intake_size, cas_image_size, cas_byte_position;
            wire [7:0] cas_intake_data;
            wire [15:0] cas_byte_address, cas_bad_crc;
            wire cas_byte_request, cas_byte_ready;
            wire [7:0] cas_byte_data;
            wire cas_playing, cas_underrun, cas_eoi, cas_link_active;

            coco_cas_jtag #(.ADDRESS_WIDTH(16), .MAX_IMAGE_BYTES(8192)) cas_host (
                .clk(MAX10_CLK1_50), .reset_n(reset_n),
                .eject(cas_eject), .intake_start(cas_intake_start),
                .intake_size(cas_intake_size), .intake_valid(cas_intake_valid),
                .intake_data(cas_intake_data), .intake_ready(cas_intake_ready),
                .intake_done(cas_intake_done), .intake_busy(cas_intake_busy),
                .intake_error(cas_intake_error), .mounted(cas_mounted),
                .image_size(cas_image_size), .rewind(cas_rewind),
                .motor_on(cas_motor), .playing(cas_playing),
                .underrun(cas_underrun), .end_of_image(cas_eoi),
                .byte_position(cas_byte_position), .bad_crc_count(cas_bad_crc),
                .host_link_active(cas_link_active)
            );

            coco_cas_buffer #(.BUFFER_BYTES(8192), .ADDRESS_WIDTH(16)) cas_store (
                .clk(MAX10_CLK1_50), .reset_n(reset_n), .eject(cas_eject),
                .intake_start(cas_intake_start), .intake_size(cas_intake_size),
                .intake_valid(cas_intake_valid), .intake_data(cas_intake_data),
                .intake_ready(cas_intake_ready), .intake_done(cas_intake_done),
                .intake_busy(cas_intake_busy), .intake_error(cas_intake_error),
                .mounted(cas_mounted), .image_size(cas_image_size),
                .byte_address(cas_byte_address), .byte_request(cas_byte_request),
                .byte_ready(cas_byte_ready), .byte_data(cas_byte_data)
            );

            coco_cas_playback #(.CLOCK_HZ(50_000_000), .ADDRESS_WIDTH(16)) cas_player (
                .clk(MAX10_CLK1_50), .reset_n(reset_n),
                .motor_on(cas_motor), .rewind(cas_rewind),
                .image_size(cas_image_size), .byte_address(cas_byte_address),
                .byte_request(cas_byte_request), .byte_ready(cas_byte_ready),
                .byte_data(cas_byte_data), .cassette_in(cas_data),
                .byte_position(cas_byte_position), .playing(cas_playing),
                .underrun(cas_underrun), .end_of_image(cas_eoi)
            );
`else
            assign cas_data = 1'b0;
`endif

            coco_native #(
                .GENERATE_COCO2(COCO2_ROMS),
                .DISK_ROM_ENABLE(DISK_ROMS)
            ) computer (
                .clk(MAX10_CLK1_50), .reset_n(reset_n),
                .coco2_select(KEY[1] & COCO2_ROMS),
                .ps2_clk(PS2_KEYBOARD_CLK), .ps2_data(PS2_KEYBOARD_DAT),
                .vid_addr(vid_addr), .vid_data(vid_data),
                .coco1_mode(coco1_mode), .grmode(grmode), .hres(hres), .cres(cres), .lpr(lpr),
                .border_color(border_color), .palette_flat(palette_flat),
                .screen_start(screen_start), .vert_fine_scrl(vert_fine_scrl),
                .hven(hven), .hor_offset(hor_offset),
                .sam_offset(sam_offset), .sam_mode(sam_mode), .gime_blink(gime_blink),
                .vdg_pins(vdg_pins),
                .coco_hsync_n(coco_hsync_n), .coco_vsync_n(coco_vsync_n),
                .cas_motor(cas_motor), .cas_data(cas_data),
                .fdc_enable(fdc_enable),
                .fdc_img_mounted(fdc_img_mounted), .fdc_img_readonly(fdc_img_readonly),
                .fdc_img_size(fdc_img_size),
                .fdc_sd_lba(fdc_sd_lba), .fdc_sd_blk_cnt(fdc_sd_blk_cnt),
                .fdc_sd_rd(fdc_sd_rd), .fdc_sd_wr(fdc_sd_wr),
                .fdc_sd_ack(fdc_sd_ack), .fdc_sd_error(fdc_sd_error),
                .fdc_sd_buff_addr(fdc_sd_buff_addr), .fdc_sd_buff_dout(fdc_sd_buff_dout),
                .fdc_sd_buff_din(fdc_sd_buff_din), .fdc_sd_buff_wr(fdc_sd_buff_wr),
                .fdc_motor_on(fdc_motor_on), .fdc_intrq(fdc_intrq), .fdc_drq(fdc_drq),
                .dbg_cpu_addr(dbg_cpu_addr), .dbg_cpu_data(dbg_cpu_data), .dbg_booted(dbg_booted)
            );

            coco_native_video video (
                .clk(MAX10_CLK1_50), .reset_n(reset_n),
                .vid_addr(vid_addr), .vid_data(vid_data),
                .coco1_mode(coco1_mode), .grmode(grmode), .hres(hres), .cres(cres), .lpr(lpr),
                .border_color(border_color), .palette_flat(palette_flat),
                .screen_start(screen_start), .vert_fine_scrl(vert_fine_scrl),
                .hven(hven), .hor_offset(hor_offset),
                .sam_offset(sam_offset), .sam_mode(sam_mode), .gime_blink(gime_blink),
                .vdg_pins(vdg_pins),
                .coco_hsync_n(coco_hsync_n), .coco_vsync_n(coco_vsync_n),
                .pixel_clock(HDMI_TX_CLK), .rgb(HDMI_TX_D), .de(HDMI_TX_DE),
                .hs(HDMI_TX_HS), .vs(HDMI_TX_VS)
            );

            wire fdc_active = fdc_sd_rd | fdc_sd_wr;
            assign LED = {HDMI_TX_INT, fdc_active, cas_motor, dbg_booted, ~native_video, ~hdmi_configured, KEY[1], ~heartbeat};
        end
    endgenerate

    assign UART_TXD = 1'b1;
endmodule
