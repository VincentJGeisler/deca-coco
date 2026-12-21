module coco_phase1 (
    input wire clk,
    input wire reset_n,
    input wire [15:0] video_address,
    output wire [7:0] video_data,
    output wire [15:0] sam,
    output wire [7:0] vdg,
    output wire native_video,
    input wire video_ready,
    output wire video_char_valid,
    output wire [7:0] video_char
);
    // Leave three clocks for address decoding and synchronous memory reads.
    reg [1:0] bus_phase;
    wire cpu_enable = bus_phase == 2'd3;
    always @(posedge clk) begin
        if (!reset_n)
            bus_phase <= 0;
        else
            bus_phase <= bus_phase + 1'b1;
    end

    wire [15:0] cpu_address;
    wire [7:0] cpu_data_out;
    reg  [7:0] cpu_data_in;
    wire cpu_read;
    wire cpu_valid;
    cpu09p cpu (
        .clk(clk), .rst_n(reset_n), .hold(!cpu_enable),
        .addr(cpu_address), .rw(cpu_read), .vma(cpu_valid),
        .data_out(cpu_data_out), .data_in(cpu_data_in),
        .irq(1'b0), .firq(1'b0), .nmi(1'b0), .halt(1'b0),
        .lic_out(), .ifetch(), .opfetch(), .ba(), .bs()
    );

    wire ram_select = cpu_address < 16'hA000;
    wire rom_select = cpu_address >= 16'hC000;
    wire access = reset_n && cpu_enable && cpu_valid;
    wire [7:0] ram_data;
    wire [7:0] rom_data;
    reg ram_bank;
    always @(posedge clk) begin
        if (!reset_n)
            ram_bank <= 1'b0;
        else if (access && !cpu_read && cpu_address == 16'hA002)
            ram_bank <= cpu_data_out[0];
    end

    // Two 64 KiB physical pages; BASIC uses the first page after reset.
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
        .clock0(clk), .address_a({ram_bank, cpu_address}),
        .data_a(cpu_data_out), .wren_a(access && ram_select && !cpu_read),
        .q_a(ram_data),
        .address_b({1'b0, video_address}), .data_b(8'h00),
        .wren_b(1'b0), .q_b(video_data)
    );

    altsyncram #(
        .operation_mode("ROM"), .width_a(8), .widthad_a(14),
        .numwords_a(16384), .outdata_reg_a("UNREGISTERED"),
        .ram_block_type("M9K"), .intended_device_family("MAX 10"),
        .init_file("../roms/ExBasROM.mif")
    ) basic_rom (
        .clock0(clk), .address_a(cpu_address[13:0]),
        .data_a(8'h00), .wren_a(1'b0), .q_a(rom_data)
    );

    wire [7:0] acia_status;
    wire [7:0] acia_rx;
    assign video_char = cpu_data_out;
    coco_jtag_acia acia (
        .clk(clk), .reset_n(reset_n),
        .read_data(access && cpu_read && cpu_address == 16'hA001),
        .write_data(access && !cpu_read && cpu_address == 16'hA001),
        .data_in(cpu_data_out), .status(acia_status), .rx_byte(acia_rx),
        .video_ready(video_ready), .video_accept(video_char_valid)
    );

    wire [7:0] pia_control, pia_read;
    coco_sam_video sam_registers (
        .clk(clk), .reset_n(reset_n), .access(access), .read_cycle(cpu_read),
        .address(cpu_address), .data_in(cpu_data_out), .sam(sam), .vdg(vdg),
        .pia_control(pia_control), .native_video(native_video), .pia_read(pia_read)
    );

    always @* begin
        cpu_data_in = 8'hFF;
        if (ram_select)
            cpu_data_in = ram_data;
        else if (cpu_address == 16'hFF22)
            cpu_data_in = pia_read;
        else if (cpu_address == 16'hFF23)
            cpu_data_in = pia_control;
        else if (cpu_address >= 16'hFFC0 && cpu_address <= 16'hFFDF)
            cpu_data_in = 8'hFF;
        else if (rom_select)
            cpu_data_in = rom_data;
        else if (cpu_address == 16'hA000)
            cpu_data_in = acia_status;
        else if (cpu_address == 16'hA001)
            cpu_data_in = acia_rx;
        else if (cpu_address == 16'hA002)
            cpu_data_in = {7'b0, ram_bank};
        else if (cpu_address == 16'hA003)
            cpu_data_in = {7'b0, native_video};
    end
endmodule
