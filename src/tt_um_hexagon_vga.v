// Super Hexagon-inspired VGA game, independent top-level module.
// Uses the standalone VGA controller in this project.
// Tiny Tapeout pin interface inspired by Daniel Robinson (Cutout1).
// Inputs: ui_in[0] = counterclockwise, ui_in[1] = clockwise (active low).
// Press either button to start; release both after losing, then press to retry.
// uio_out: elapsed whole seconds (0..99). Clock: 25 MHz.

module tt_um_hexagon_vga (
    input wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input wire ena,
    input wire clk,
    input wire rst_n
);
    wire [9:0] h_count, v_count;
    wire h_sync, v_sync, bright;
    vgaControl controller (clk, rst_n, h_sync, v_sync, bright, h_count, v_count);

    // Synchronize the active-low external buttons to the pixel clock.
    reg [1:0] buttons_meta, buttons;
    always @(posedge clk) begin
        if (!rst_n) begin
            buttons_meta <= 2'b11;
            buttons <= 2'b11;
        end else begin
            buttons_meta <= ui_in[1:0];
            buttons <= buttons_meta;
        end
    end
    wire left_pressed = !buttons[0];
    wire right_pressed = !buttons[1];
    wire any_pressed = left_pressed | right_pressed;
    // Update exactly once per frame, during vertical blanking.
    wire frame_tick = (h_count == 10'd0) && (v_count == 10'd490);

    localparam [1:0] WAITING = 2'd0, PLAYING = 2'd1, LOST = 2'd2;
    reg [1:0] state;
    reg restart_armed;
    reg [4:0] player_pos;
    reg [8:0] wall0, wall1, wall2;
    reg [2:0] gap0, gap1, gap2;
    reg [7:0] lfsr;
    reg [7:0] score;
    reg [5:0] frame_count;
    reg [3:0] tens, ones;

    // 24 locations on a hexagonal orbit; screen Y increases downwards.
    reg [4:0] next_pos;
    always @* begin
        next_pos = player_pos;
        if (left_pressed && !right_pressed)
            next_pos = (player_pos == 5'd0) ? 5'd23 : player_pos - 5'd1;
        else if (right_pressed && !left_pressed)
            next_pos = (player_pos == 5'd23) ? 5'd0 : player_pos + 5'd1;
    end

    // Returns the six wall sectors, aligned with the 24 orbit locations.
    function [2:0] orbit_sector;
        input [4:0] pos;
        begin
            if (pos <= 5'd2 || pos >= 5'd22) orbit_sector = 3'd0;
            else if (pos <= 5'd6)        orbit_sector = 3'd1;
            else if (pos <= 5'd9)        orbit_sector = 3'd2;
            else if (pos <= 5'd14)       orbit_sector = 3'd3;
            else if (pos <= 5'd17)       orbit_sector = 3'd4;
            else                      orbit_sector = 3'd5;
        end
    endfunction

    wire [2:0] next_sector = orbit_sector(next_pos);
    wire [2:0] speed = (score >= 8'd30) ? 3'd4 :
                       (score >= 8'd10) ? 3'd3 : 3'd2;
    wire [8:0] step = {6'b0, speed};
    wire [8:0] next_wall0 = (wall0 <= step) ? 9'd300 : wall0 - step;
    wire [8:0] next_wall1 = (wall1 <= step) ? 9'd300 : wall1 - step;
    wire [8:0] next_wall2 = (wall2 <= step) ? 9'd300 : wall2 - step;
    wire [2:0] random_gap = (lfsr[2:0] >= 3'd6) ? lfsr[2:0] - 3'd6 : lfsr[2:0];

    // Walls have thickness 12. Player occupies approximately r = 51..65.
    // Collision uses a radial margin and the player's center sector.
    function hits;
        input [8:0] radius;
        input [2:0] gap;
        input [2:0] sector;
        begin
            hits = (radius >= 9'd39) && (radius <= 9'd65) && (sector != gap);
        end
    endfunction
    wire collision = hits(next_wall0, gap0, next_sector) |
                     hits(next_wall1, gap1, next_sector) |
                     hits(next_wall2, gap2, next_sector);

    always @(posedge clk) begin
        if (!rst_n) begin
            state <= WAITING;
            restart_armed <= 1'b0;
            player_pos <= 5'd0;
            wall0 <= 9'd140; wall1 <= 9'd240; wall2 <= 9'd340;
            gap0 <= 3'd1; gap1 <= 3'd4; gap2 <= 3'd0;
            lfsr <= 8'hA7;
            score <= 8'd0;
            frame_count <= 6'd0;
            tens <= 4'd0; ones <= 4'd0;
        end else if (frame_tick && ena) begin
            lfsr <= {lfsr[6:0], lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3]};
            case (state)
                WAITING, LOST: begin
                    if (!any_pressed) restart_armed <= 1'b1;
                    if (any_pressed && restart_armed) begin
                        state <= PLAYING;
                        restart_armed <= 1'b0;
                        player_pos <= 5'd0;
                        wall0 <= 9'd140; wall1 <= 9'd240; wall2 <= 9'd340;
                        gap0 <= 3'd1; gap1 <= 3'd4; gap2 <= 3'd0;
                        score <= 8'd0;
                        frame_count <= 6'd0;
                        tens <= 4'd0; ones <= 4'd0;
                    end
                end
                PLAYING: begin
                    player_pos <= next_pos;
                    wall0 <= next_wall0; wall1 <= next_wall1; wall2 <= next_wall2;
                    if (wall0 <= step) gap0 <= random_gap;
                    if (wall1 <= step) gap1 <= random_gap;
                    if (wall2 <= step) gap2 <= random_gap;
                    if (collision) begin
                        state <= LOST;
                        restart_armed <= 1'b0;
                    end else if (frame_count == 6'd59) begin
                        frame_count <= 6'd0;
                        if (score < 8'd99) begin
                            score <= score + 8'd1;
                            if (ones == 4'd9) begin
                                ones <= 4'd0;
                                tens <= tens + 4'd1;
                            end else ones <= ones + 4'd1;
                        end
                    end else frame_count <= frame_count + 6'd1;
                end
                default: state <= WAITING;
            endcase
        end
    end

    // Pixel coordinates relative to the center of the visible screen.
    wire signed [10:0] x = $signed({1'b0, h_count}) - 11'sd320;
    wire signed [10:0] y = $signed({1'b0, v_count}) - 11'sd240;
    wire [10:0] ax = (x < 11'sd0) ? $unsigned(-x) : $unsigned(x);
    wire [10:0] ay = (y < 11'sd0) ? $unsigned(-y) : $unsigned(y);
    // Approximate sqrt(3) by 1.75 using shifts, not a multiplier.
    // r = max(|x|, (|x| + 1.75*|y|)/2).
    wire [10:0] diagonal = (ax + ay + (ay >> 1) + (ay >> 2)) >> 1;
    wire [10:0] radius = (ax >= diagonal) ? ax : diagonal;
    reg [2:0] sector;
    always @* begin
        if (ax >= diagonal) sector = (x < 11'sd0) ? 3'd3 : 3'd0;
        else if (y >= 11'sd0) sector = (x < 11'sd0) ? 3'd2 : 3'd1;
        else sector = (x < 11'sd0) ? 3'd4 : 3'd5;
    end

    wire hub = (radius >= 11'd36) && (radius <= 11'd40);
    wire obstacle = ((radius >= {2'b0,wall0}) && (radius < {2'b0,wall0}+11'd12) && (sector != gap0)) |
                    ((radius >= {2'b0,wall1}) && (radius < {2'b0,wall1}+11'd12) && (sector != gap1)) |
                    ((radius >= {2'b0,wall2}) && (radius < {2'b0,wall2}+11'd12) && (sector != gap2));

    // Lookup the player center. No sin/cos, division, or large ROM needed.
    reg signed [10:0] px, py;
    always @* begin
        case (player_pos)
            5'd0:  begin px= 11'sd58; py= 11'sd0;  end
            5'd1:  begin px= 11'sd58; py= 11'sd17; end
            5'd2:  begin px= 11'sd58; py= 11'sd33; end
            5'd3:  begin px= 11'sd44; py= 11'sd41; end
            5'd4:  begin px= 11'sd29; py= 11'sd50; end
            5'd5:  begin px= 11'sd15; py= 11'sd58; end
            5'd6:  begin px= 11'sd0;  py= 11'sd66; end
            5'd7:  begin px=-11'sd15; py= 11'sd58; end
            5'd8:  begin px=-11'sd29; py= 11'sd50; end
            5'd9:  begin px=-11'sd44; py= 11'sd41; end
            5'd10: begin px=-11'sd58; py= 11'sd33; end
            5'd11: begin px=-11'sd58; py= 11'sd17; end
            5'd12: begin px=-11'sd58; py= 11'sd0;  end
            5'd13: begin px=-11'sd58; py=-11'sd17; end
            5'd14: begin px=-11'sd58; py=-11'sd33; end
            5'd15: begin px=-11'sd44; py=-11'sd41; end
            5'd16: begin px=-11'sd29; py=-11'sd50; end
            5'd17: begin px=-11'sd15; py=-11'sd58; end
            5'd18: begin px= 11'sd0;  py=-11'sd66; end
            5'd19: begin px= 11'sd15; py=-11'sd58; end
            5'd20: begin px= 11'sd29; py=-11'sd50; end
            5'd21: begin px= 11'sd44; py=-11'sd41; end
            5'd22: begin px= 11'sd58; py=-11'sd33; end
            5'd23: begin px= 11'sd58; py=-11'sd17; end
            default: begin px=11'sd58; py=11'sd0; end
        endcase
    end

    // Small outward-facing triangular sprite, using only add/subtract/compare.
    // Extend operands explicitly before signed arithmetic (Verilator lint).
    wire signed [12:0] sx = $signed({{2{x[10]}}, x}) - $signed({{2{px[10]}}, px});
    wire signed [12:0] sy = $signed({{2{y[10]}}, y}) - $signed({{2{py[10]}}, py});
    reg signed [12:0] forward, side;
    always @* begin
        case (orbit_sector(player_pos))
            3'd0: begin forward=sx;     side=sy;    end
            3'd1: begin forward=sx+sy;  side=sx-sy; end
            3'd2: begin forward=sy-sx;  side=sx+sy; end
            3'd3: begin forward=-sx;    side=sy;    end
            3'd4: begin forward=-sx-sy; side=sx-sy; end
            default: begin forward=sx-sy; side=sx+sy; end
        endcase
    end
    wire signed [12:0] side_mag = (side < 13'sd0) ? -side : side;
    wire player_pixel = (forward >= -13'sd7) && (forward <= 13'sd7) &&
                        (side_mag <= ((13'sd7 - forward) >>> 1));

    // Two seven-segment digits in the upper-right corner (whole seconds).
    function [6:0] segments;
        input [3:0] digit;
        begin
            case (digit)
                4'd0: segments=7'b1111110; 4'd1: segments=7'b0110000;
                4'd2: segments=7'b1101101; 4'd3: segments=7'b1111001;
                4'd4: segments=7'b0110011; 4'd5: segments=7'b1011011;
                4'd6: segments=7'b1011111; 4'd7: segments=7'b1110000;
                4'd8: segments=7'b1111111; 4'd9: segments=7'b1111011;
                default: segments=7'b0000000;
            endcase
        end
    endfunction
    wire hud_area = (h_count >= 10'd572) && (h_count < 10'd628) &&
                    (v_count >= 10'd12) && (v_count < 10'd48);
    wire hud_ones = (h_count >= 10'd600);
    wire [9:0] hx = h_count - (hud_ones ? 10'd600 : 10'd572);
    wire [9:0] hy = v_count - 10'd12;
    wire [6:0] seg = segments(hud_ones ? ones : tens);
    wire digit_pixel = hud_area && (
        (seg[6] && hx>=10'd4 && hx<10'd20 && hy<10'd4) |
        (seg[5] && hx>=10'd20 && hx<10'd24 && hy>=10'd4 && hy<10'd16) |
        (seg[4] && hx>=10'd20 && hx<10'd24 && hy>=10'd20 && hy<10'd32) |
        (seg[3] && hx>=10'd4 && hx<10'd20 && hy>=10'd32 && hy<10'd36) |
        (seg[2] && hx<10'd4 && hy>=10'd20 && hy<10'd32) |
        (seg[1] && hx<10'd4 && hy>=10'd4 && hy<10'd16) |
        (seg[0] && hx>=10'd4 && hx<10'd20 && hy>=10'd16 && hy<10'd20));

    // RGB 2 bits per channel, generated directly from geometry each pixel.
    reg [1:0] red, green, blue;
    always @(posedge clk) begin
        if (!rst_n || !ena || !bright) begin
            {red,green,blue} <= 6'b000000;
        end else if (digit_pixel) begin
            {red,green,blue} <= 6'b111111;
        end else if (hud_area) begin
            {red,green,blue} <= 6'b000000;
        end else if (player_pixel) begin
            {red,green,blue} <= 6'b111110;
        end else if (hub || obstacle) begin
            {red,green,blue} <= (state == LOST) ? 6'b110000 : 6'b111000;
        end else if (sector[0]) begin
            {red,green,blue} <= 6'b010000;
        end else begin
            {red,green,blue} <= 6'b010100;
        end
    end

    // Delay sync by the same one pixel clock as registered RGB.
    reg hs_q, vs_q;
    always @(posedge clk) begin
        if (!rst_n) begin hs_q <= 1'b1; vs_q <= 1'b1; end
        else begin hs_q <= h_sync; vs_q <= v_sync; end
    end
    assign uo_out = {hs_q, blue[0], green[0], red[0],
                     vs_q, blue[1], green[1], red[1]};
    assign uio_out = score;
    assign uio_oe = 8'hFF;
    wire _unused_ok = &{1'b0, ui_in[7:2], uio_in};
endmodule
