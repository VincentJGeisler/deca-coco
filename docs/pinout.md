# DECA pin assignments

Target 10M50DAF484C6G, 484-ball package. Locations below were extracted from the DECA board community's [full Quartus template](https://github.com/DECAfpga/DECA_board/blob/main/Templates/deca-template-full/deca_top.qsf), with expansion header voltage and connector numbering cross-checked against the Terasic [user manual](https://github.com/DECAfpga/DECA_board/blob/main/Documents/DECA_User_manual.pdf) and [schematic](https://github.com/DECAfpga/DECA_board/blob/main/Documents/Schematic_DECA.pdf), sheet 12.

| Signal | FPGA ball(s), in ascending bit order | I/O standard | Function |
|---|---|---|---|
| MAX10_CLK1_50 | M8 | 2.5 V | System clock, bank 2 |
| KEY[0:1] | H21, H22 | 1.5 V Schmitt trigger | Active-low reset and button |
| LED[0:7] | C7, C8, A6, B7, C4, A5, B4, C5 | 1.2 V | Active-low LEDs |
| HDMI_TX_CLK | A20 | 1.8 V | Pixel clock |
| HDMI_TX_D[0:23] | C18, D17, C17, C19, D14, B19, D13, A19, C14, A17, B16, C15, A14, A15, A12, A16, A13, C16, C12, B17, B12, B14, A18, C13 | 1.8 V | RGB video bus |
| HDMI_TX_DE | C9 | 1.8 V | Data enable |
| HDMI_TX_HS | B11 | 1.8 V | Horizontal sync |
| HDMI_TX_VS | C11 | 1.8 V | Vertical sync |
| HDMI_TX_INT | B10 | 1.8 V | Transmitter interrupt input |
| HDMI_I2C_SCL | C10 | 1.8 V | Control clock, open drain |
| HDMI_I2C_SDA | B15 | 1.8 V | Control data, open drain |
| UART_TXD | W18 | 3.3-V LVTTL | P8 pin 3, GPIO0_D0 |
| UART_RXD | Y18 | 3.3-V LVTTL | P8 pin 4, GPIO0_D1 |
| PS2_KEYBOARD_CLK | Y5 | 3.3-V LVTTL | Optional P9 pin 11, GPIO1_D0 |
| PS2_KEYBOARD_DAT | Y6 | 3.3-V LVTTL | Optional P9 pin 12, GPIO1_D1 |

## Electrical constraints

- Banks 3 and 4 are 3.3 V and supply the selected P9 and P8 GPIO respectively. Connect a 3.3 V TTL USB UART adapter with its RX to P8-3, TX to P8-4, and ground to P8-1 or P8-2. RS-232 voltage levels and 5 V logic require appropriate level conversion.
- PS/2 uses open-drain clock and data. Use 3.3 V pull-ups on the FPGA side and a bidirectional level shifter for a 5 V keyboard. P9-1 and P9-2 provide ground. P9 includes both 3.3 V and 5 V power pins, plus analog inputs rated 2.5 V. Consult the schematic for power and analog connector positions before connecting anything.
- The board uses lower-voltage banks for the 2.5 V clock, 1.5 V buttons, 1.2 V LEDs and 1.8 V ADV7513 interfaces. Preserve their assigned standards. The template disables dedicated configuration pins to accommodate the 1.2 V bank 8. Unused pins are reserved as tri-stated inputs.
- HDMI audio I2S signals in the template are also 1.8 V. Their locations are A9, A11, A8, B8 (I2S[0:3]), A10 (LRCLK), A7 (MCLK), and D12 (SCLK). They will be added when audio is implemented.

The first Phase 1 build keeps HDMI data and timing low. The video build drives the ADV7513 with RGB, sync and a forwarded pixel clock, using the onboard 1.8 V I2C pull-ups for configuration. PS/2 is released and the optional physical UART TX stays idle high. The implemented console uses the onboard USB-Blaster II JTAG interface at J10 (UB2). The programming port can power the DECA for basic bring-up; the board's rated external supply is 5 V, 3 A for use with higher peripheral loads.

## Phase 2 USB keyboard (planned)

The onboard TUSB1210 PHY connects to the mini-USB AB OTG connector. A mini-USB OTG host adapter with a USB-A receptacle can connect a standard wired keyboard. The USB host implementation must manage PHY initialization, USB VBUS power and overcurrent, low/full-speed transactions, enumeration and HID reports. These additional pins are from the Terasic user manual, table 3-15; add the final assignments when implementing the ULPI interface after checking the board revision and clock direction against the schematic.

| USB signal | FPGA ball(s) | I/O standard |
|---|---|---|
| USB_DATA[0:7] | E12, E13, H13, E14, H14, D15, E15, F15 | 1.8 V |
| USB_NXT | H12 | 1.8 V |
| USB_DIR | J13 | 1.8 V |
| USB_STP | J12 | 1.8 V |
| USB_CS | J11 | 1.8 V |
| USB_RESET_n | E16 | 1.8 V |
| USB_CLKIN | H11 | 1.2 V |
| USB_FAULT_n | D8 | 1.2 V |

## Phase 2 Ethernet (planned)

The onboard DP83620 10/100 PHY connects to the FPGA via MII. The following assignments are from the DECA user manual, table 3-13. Add them to the Quartus project when implementing the Ethernet MAC and MDIO management interface.

| Signal | FPGA ball(s) | I/O standard |
|---|---|---|
| NET_TX_EN | P3 | 2.5 V |
| NET_TX_CLK | T5 | 2.5 V |
| NET_TXD[0:3] | U2, W1, N9, W2 | 2.5 V |
| NET_RX_DV | P4 | 2.5 V |
| NET_RX_ER | V1 | 2.5 V |
| NET_RXD[0:3] | U5, U4, R7, P8 | 2.5 V |
| NET_RX_CLK | T6 | 2.5 V |
| NET_RESET_n | R3 | 2.5 V |
| NET_MDIO | N8 | 2.5 V |
| NET_MDC | R5 | 2.5 V |
| NET_COL | R4 | 2.5 V |
| NET_CRS | P5 | 2.5 V |
| NET_PCF_EN | V9 | 3.3 V |
