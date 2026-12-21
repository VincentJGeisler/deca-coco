`timescale 1ns/1ps
module tb_coco_text_fetch;
reg clk=0; always #10 clk=~clk;
reg reset_n=0; wire[16:0] vid_addr; reg[7:0] vid_data=0;
reg[7:0] text[0:31]; integer i,n=0;
coco_native_video #(.FONT_MIF("roms/coco3_font.mif")) dut(
.clk(clk),.reset_n(reset_n),.vid_addr(vid_addr),.vid_data(vid_data),
.coco1_mode(1'b1),.grmode(1'b0),.hres(4'd0),.cres(2'd0),.lpr(3'd0),
.border_color(6'd0),.palette_flat(96'd0),.screen_start(17'h10000),.vert_fine_scrl(4'd0),
.hven(1'b0),.hor_offset(7'd0),.sam_offset(7'd2),.sam_mode(3'd0),.gime_blink(1'b0),.vdg_pins(8'd0));
always @(posedge clk) vid_data <= text[vid_addr[4:0]];
always @(posedge clk) if(dut.lb_wren && n<32) begin
 if(dut.lb_waddr[5:0]!==n) $fatal(1,"Column index got=%d expected=%d",dut.lb_waddr,n);
 if(dut.char_code!==text[n]) $fatal(1,"Character column=%d got=%h expected=%h",n,dut.char_code,text[n]);
 if(n==30 && dut.lb_wdata!==32'h99999999) $fatal(1,"Space glyph incorrect %h",dut.lb_wdata);
 if(n==31 && dut.lb_wdata!==32'h77777777) $fatal(1,"Cursor block incorrect %h",dut.lb_wdata);
 n=n+1;
 if(n==32) begin $display("COCO_TEXT_FETCH_PASS");$finish;end
end
initial begin
 for(i=0;i<32;i=i+1) text[i]=i+1;
 text[30]=8'h60;text[31]=8'hff;
 repeat(5) @(negedge clk);reset_n=1;
 force dut.v_count=10'd47;force dut.h_count=10'd640;force dut.pix_phase=0;
 @(negedge clk);release dut.v_count;release dut.h_count;release dut.pix_phase;
 #20000;$fatal(1,"Text fetch timed out, columns=%d",n);
end
endmodule
