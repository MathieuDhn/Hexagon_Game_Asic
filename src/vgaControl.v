// Standalone VGA timing generator, 640x480, active-low sync.
// 25 MHz pixel clock -> 59.52 Hz refresh (800 x 525 total).
module vgaControl (
    input wire clk, input wire rst_n,
    output wire h_sync, output wire v_sync, output wire bright,
    output reg [9:0] h_count, output reg [9:0] v_count
);
    always @(posedge clk) begin
        if (!rst_n) begin h_count <= 0; v_count <= 0; end
        else if (h_count == 10'd799) begin
            h_count <= 0;
            if (v_count == 10'd524) v_count <= 0;
            else v_count <= v_count + 10'd1;
        end else h_count <= h_count + 10'd1;
    end
    assign h_sync = !(h_count >= 10'd656 && h_count < 10'd752);
    assign v_sync = !(v_count >= 10'd490 && v_count < 10'd492);
    assign bright = (h_count < 10'd640 && v_count < 10'd480);
endmodule
