`timescale 1ns/1ps
module tb_pia_cart;
reg clk=0; always #10 clk=~clk;
reg reset_n=0, bus_commit=0, rw=1, cart_int_n=1;
reg allow_irq=0;
reg [15:0] addr=0; reg [7:0] data_in=0;
wire [7:0] data_out; wire firq_n;
coco_pia dut(.clk(clk),.reset_n(reset_n),.bus_commit(bus_commit),.addr(addr),.rw(rw),.data_in(data_in),.data_out(data_out),.keys(73'd0),.shift(1'b0),.shift_override(1'b0),.joy_cmp(1'b1),.hsync_n(1'b1),.vsync_n(1'b1),.cart_int_n(cart_int_n),.cas_data(1'b0),.firq_n(firq_n));
task tick; begin @(negedge clk); bus_commit=1; @(negedge clk); bus_commit=0; repeat(6) @(negedge clk); end endtask
task write_reg(input [15:0] a,input [7:0] v); begin addr=a;data_in=v;rw=0;tick;rw=1;addr=0;end endtask
task check_idle(input [7:0] control); begin
write_reg(16'hff23,control);
repeat(5) tick;
addr=16'hff23; #1;
if(!firq_n || data_out[7]) $fatal(1,"Inactive cartridge triggered interrupt control=%h status=%h firq=%b",control,data_out,firq_n);
addr=0;
end endtask
always @(posedge clk) if(reset_n && !allow_irq && !firq_n) $fatal(1,"Transient false FIRQ control=%h",data_in);
initial begin
repeat(5) @(negedge clk);reset_n=1;
check_idle(8'h34);check_idle(8'h35);check_idle(8'h37);check_idle(8'h35);check_idle(8'h37);
// Both selected physical edges must still latch and clear a real interrupt.
write_reg(16'hff23,8'h35);repeat(5) tick;
allow_irq=1;cart_int_n=0;repeat(5) tick;
if(firq_n) $fatal(1,"Missing falling-edge cartridge FIRQ");
cart_int_n=1;addr=16'hff22;tick;addr=0;repeat(5) tick;
if(!firq_n) $fatal(1,"Cartridge FIRQ did not clear");
allow_irq=0;check_idle(8'h37);
cart_int_n=0;repeat(5) tick;
if(!firq_n) $fatal(1,"Wrong edge triggered rising-edge configuration");
allow_irq=1;cart_int_n=1;repeat(5) tick;
if(firq_n) $fatal(1,"Missing rising-edge cartridge FIRQ");
addr=16'hff22;tick;addr=0;repeat(5) tick;
if(!firq_n) $fatal(1,"Rising-edge cartridge FIRQ did not clear");
$display("PIA_CART_EDGE_TEST_PASS");$finish;
end
endmodule
