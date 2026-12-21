`timescale 1ns/1ps
module tb_coco_serial_cursor;
reg clk=0;always #10 clk=~clk;
reg reset_n=0,wr=0;reg[7:0] data=0;integer n=0;reg[7:0] output_bytes[0:127];integer i;
coco_serial_bridge dut(.clk(clk),.reset_n(reset_n),.kb_ready(1'b1),.cpu_wr_commit(wr),.cpu_phys_addr(17'h10400),.cpu_wr_data(data),.text_base(17'h10400),.text_bytes(11'd512),.text_row_bytes(8'd32),.text_two_byte(1'b0));
always @(posedge clk) if(dut.jtag_uart.host_tx_valid && n<128) begin output_bytes[n]=dut.jtag_uart.host_tx_byte;n=n+1;end
task put(input[7:0] b);begin @(negedge clk);data=b;wr=1;@(negedge clk);wr=0;repeat(6) @(negedge clk);end endtask
initial begin
repeat(5) @(negedge clk);reset_n=1;repeat(10) @(negedge clk);
for(i=0;i<8;i=i+1) put(8'h8f+i*16);
put(8'h01);put(8'h60);put(8'h34);
repeat(500) @(negedge clk);
if(n!=3 || output_bytes[0]!="A" || output_bytes[1]!=" " || output_bytes[2]!="4") $fatal(1,"Unexpected mirrored bytes count=%d first=%h %h %h",n,output_bytes[0],output_bytes[1],output_bytes[2]);
$display("SERIAL_CURSOR_FILTER_PASS");$finish;
end
endmodule
