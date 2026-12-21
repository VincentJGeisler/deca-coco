// Character stream mirror in the MC6847's 32-column, 16-row text format.
module coco_text_console (
    input wire clk,
    input wire reset_n,
    input wire char_valid,
    input wire [7:0] char_in,
    output wire ready,
    input wire [3:0] read_row,
    input wire [4:0] read_column,
    output reg [7:0] read_data
);
    (* ramstyle = "M9K" *) reg [7:0] cells [0:511];
    reg [3:0] head, row;
    reg [4:0] column;
    reg wrapped;
    reg clearing;
    reg [8:0] clear_address;
    reg [9:0] clear_remaining;
    wire [3:0] read_physical_row = head + read_row;
    wire [3:0] write_physical_row = head + row;
    assign ready = !clearing;

    always @(posedge clk) begin
        read_data <= cells[{read_physical_row, read_column}];
        if (!reset_n) begin
            head <= 0;
            row <= 0;
            column <= 0;
            wrapped <= 0;
            clearing <= 1;
            clear_address <= 0;
            clear_remaining <= 10'd512;
        end else if (clearing) begin
            cells[clear_address] <= 8'h60;
            clear_address <= clear_address + 1'b1;
            clear_remaining <= clear_remaining - 1'b1;
            if (clear_remaining == 1)
                clearing <= 0;
        end else if (char_valid) begin
            if (char_in == 8'h0C) begin // Form feed / clear screen
                head <= 0;
                row <= 0;
                column <= 0;
                wrapped <= 0;
                clearing <= 1;
                clear_address <= 0;
                clear_remaining <= 10'd512;
            end else if (char_in == 8'h0D) begin
                column <= 0;
            end else if (char_in == 8'h08) begin
                if (column != 0) begin
                    column <= column - 1'b1;
                    cells[{write_physical_row, column - 5'd1}] <= 8'h60;
                end
            end else if (char_in == 8'h0A || (char_in >= 8'h20 && char_in <= 8'h7A)) begin
                if (char_in == 8'h0A) begin
                    column <= 0;
                    wrapped <= 0;
                end else begin
                    // Actual 6847 character encoding: lowercase uses inverse uppercase.
                    if (char_in >= 8'h61 && char_in <= 8'h7A)
                        cells[{write_physical_row, column}] <= char_in - 8'h60;
                    else
                        cells[{write_physical_row, column}] <= 8'h40 | (char_in & 8'h3F);
                    column <= column + 1'b1;
                    wrapped <= column == 31;
                end
                if ((char_in == 8'h0A && !wrapped) || (char_in != 8'h0A && column == 31)) begin
                    if (row == 15) begin
                        head <= head + 1'b1;
                        clear_address <= {head, 5'b0};
                        clear_remaining <= 32;
                        clearing <= 1;
                    end else row <= row + 1'b1;
                end
            end
        end
    end
endmodule
