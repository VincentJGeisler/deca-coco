create_clock -name sys_clk -period 20.000 [get_ports {MAX10_CLK1_50}]
create_generated_clock -name hdmi_pixel -source [get_ports {MAX10_CLK1_50}] -divide_by 2 [get_ports {HDMI_TX_CLK}]
derive_pll_clocks
derive_clock_uncertainty
# Asynchronous pushbuttons enter the reset synchronizer and LED indicator.
set_false_path -from [get_ports {KEY[*]}]
set_false_path -from [get_ports {PS2_KEYBOARD_CLK PS2_KEYBOARD_DAT}]
set_clock_groups -asynchronous -group [get_clocks {altera_reserved_tck}]
# JTAG hub debug infrastructure - not part of the design timing path
set_false_path -from [get_clocks {altera_reserved_tck}] -to [get_clocks {altera_reserved_tck}]
