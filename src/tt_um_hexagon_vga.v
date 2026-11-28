// Super Hexagon-inspired VGA game, independent top-level module.
// Uses the standalone VGA controller in this project.
// Tiny Tapeout pin interface inspired by Daniel Robinson (Cutout1).
// Inputs: ui_in[0] = counterclockwise, ui_in[1] = clockwise (active low).
// ui_in[5] = invincibility (active high), can be changed during play.
// Press either button to start; release both after losing, then press to retry.
// V9: restore V7 sprite, robust raster anchoring; ui_in[7] = 2x2 detail mode.
// Full detail is default; VGA timing, collision and game speed are unchanged.
// Reverse camera direction OR swap background colors every 180..450 pixels
// of obstacle travel (2..5 s initially, 0.75..1.875 s at maximum speed, at 60 Hz).
// If rotation is disabled, the event always swaps the background.
// Reuses the existing LFSR; events are updated only during vertical blanking.
// Speed in quarter-pixels/frame: 6..16 (1.5..4 px/frame), +1 every 5 seconds.
// V11: one point per recycled obstacle, up to 999 points on screen.
// uio_out: binary obstacle score, saturating at 255. Clock: 25 MHz.
// Assumes 800 x 525 pixel clocks/frame (16.8 ms at 25 MHz).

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
    reg invincible_meta, invincible;
    always @(posedge clk) begin
        if (!rst_n) begin
            buttons_meta <= 2'b11;
            buttons <= 2'b11;
            invincible_meta <= 1'b0;
            invincible <= 1'b0;
        end else begin
            buttons_meta <= ui_in[1:0];
            buttons <= buttons_meta;
            invincible_meta <= ui_in[5];
            invincible <= invincible_meta;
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
    // A set bit means the corresponding 60-degree sector contains a wall.
    reg [5:0] mask0, mask1, mask2;
    reg pattern_spiral;
    reg [2:0] pattern_sector;
    reg [1:0] pattern_phase;
    reg spiral_reverse;
    // Q2 fixed-point speed; the fractional accumulator preserves subpixel steps.
    localparam [4:0] START_SPEED_Q = 5'd6;
    localparam [4:0] MAX_SPEED_Q = 5'd16;
    reg [4:0] speed_q;
    reg [1:0] speed_phase;
    reg [7:0] lfsr;
    reg [7:0] score;
    // Difficulty is independent of the obstacle score.
    // One frame = 21 * 0.8 ms; five seconds = 6250 * 0.8 ms.
    reg [12:0] difficulty_phase;
    wire [12:0] difficulty_sum = difficulty_phase + 13'd21;
    reg [3:0] hundreds, tens, ones;
    wire score_full = (hundreds == 4'd9) && (tens == 4'd9) && (ones == 4'd9);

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
    // Shared speed for all rings, maintaining their radial separation.
    wire [5:0] speed_sum = {1'b0, speed_q} + {4'b0, speed_phase};
    wire [8:0] step = {5'b0, speed_sum[5:2]};
    wire spawn0 = (wall0 <= step);
    wire spawn1 = (wall1 <= step);
    wire spawn2 = (wall2 <= step);
    wire spawn = spawn0 | spawn1 | spawn2;
    // Preserve overshoot at wrap to keep rings exactly 100 pixels apart.
    wire [8:0] next_wall0 = spawn0 ? (9'd300 + wall0 - step) : wall0 - step;
    wire [8:0] next_wall1 = spawn1 ? (9'd300 + wall1 - step) : wall1 - step;
    wire [8:0] next_wall2 = spawn2 ? (9'd300 + wall2 - step) : wall2 - step;

    // Each ring has exactly one open sector. Choose classic or spiral
    // for each group of three rings. Spiral gaps move by 60 degrees per ring.
    wire [2:0] random_sector = (lfsr[2:0] >= 3'd6) ?
                                lfsr[2:0] - 3'd6 : lfsr[2:0];
    wire random_spiral = lfsr[5];
    reg [5:0] new_mask;
    always @* begin
        case (pattern_sector)
            3'd0: new_mask = 6'b111110;
            3'd1: new_mask = 6'b111101;
            3'd2: new_mask = 6'b111011;
            3'd3: new_mask = 6'b110111;
            3'd4: new_mask = 6'b101111;
            3'd5: new_mask = 6'b011111;
            default: new_mask = 6'b111110;
        endcase
    end
    wire [2:0] sector_plus1 = (pattern_sector == 3'd5) ? 3'd0 : pattern_sector + 3'd1;
    wire [2:0] sector_minus1 = (pattern_sector == 3'd0) ? 3'd5 : pattern_sector - 3'd1;

    // Walls have thickness 12. Preserve the original center-sector collision
    // model, with radial margin. The same mask is used for drawing and hits.
    function hits;
        input [8:0] radius;
        input [5:0] wall_mask;
        input [2:0] sector;
        begin
            hits = (radius >= 9'd39) && (radius <= 9'd65) && wall_mask[sector];
        end
    endfunction
    wire collision = hits(next_wall0, mask0, next_sector) |
                     hits(next_wall1, mask1, next_sector) |
                     hits(next_wall2, mask2, next_sector);

    always @(posedge clk) begin
        if (!rst_n) begin
            state <= WAITING;
            restart_armed <= 1'b0;
            player_pos <= 5'd0;
            wall0 <= 9'd140; wall1 <= 9'd240; wall2 <= 9'd340;
            mask0 <= 6'b111110; // initial spiral: gaps 0, 1, 2
            mask1 <= 6'b111101;
            mask2 <= 6'b111011;
            pattern_spiral <= 1'b1; // continue the initial spiral
            pattern_sector <= 3'd3;
            pattern_phase <= 2'd0;
            spiral_reverse <= 1'b0;
            speed_q <= START_SPEED_Q;
            speed_phase <= 2'd0;
            lfsr <= 8'hA7;
            score <= 8'd0;
            difficulty_phase <= 13'd0;
            hundreds <= 4'd0; tens <= 4'd0; ones <= 4'd0;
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
                        mask0 <= 6'b111110; // initial spiral: gaps 0, 1, 2
                        mask1 <= 6'b111101;
                        mask2 <= 6'b111011;
                        pattern_spiral <= 1'b1; // continue the initial spiral
                        pattern_sector <= 3'd3;
                        pattern_phase <= 2'd0;
                        spiral_reverse <= 1'b0;
                        speed_q <= START_SPEED_Q;
                        speed_phase <= 2'd0;
                        score <= 8'd0;
                        difficulty_phase <= 13'd0;
                        hundreds <= 4'd0; tens <= 4'd0; ones <= 4'd0;
                    end
                end
                PLAYING: begin
                    player_pos <= next_pos;
                    wall0 <= next_wall0; wall1 <= next_wall1; wall2 <= next_wall2;
                    speed_phase <= speed_sum[1:0];
                    if (spawn0) mask0 <= new_mask;
                    if (spawn1) mask1 <= new_mask;
                    if (spawn2) mask2 <= new_mask;
                    if (spawn) begin
                        if (pattern_phase == 2'd2) begin
                            pattern_phase <= 2'd0;
                            pattern_spiral <= random_spiral;
                            pattern_sector <= random_sector;
                            spiral_reverse <= lfsr[6];
                        end else begin
                            pattern_phase <= pattern_phase + 2'd1;
                            if (pattern_spiral)
                                pattern_sector <= spiral_reverse ? sector_minus1 : sector_plus1;
                            else
                                pattern_sector <= random_sector;
                        end
                    end
                    // Fatal collisions take priority: no point on a fatal frame.
                    if (collision && !invincible) begin
                        state <= LOST;
                        restart_armed <= 1'b0;
                    end else begin
                        // Rings are separated by 100 px and step <= 4 px:
                        // at most one ring can be recycled in a frame.
                        if (spawn) begin
                            if (score != 8'hFF) score <= score + 8'd1;
                            if (!score_full) begin
                                if (ones == 4'd9) begin
                                    ones <= 4'd0;
                                    if (tens == 4'd9) begin
                                        tens <= 4'd0;
                                        hundreds <= hundreds + 4'd1;
                                    end else tens <= tens + 4'd1;
                                end else ones <= ones + 4'd1;
                            end
                        end
                        // Keep the original +0.25 px/frame every five seconds.
                        if (speed_q < MAX_SPEED_Q) begin
                            if (difficulty_sum >= 13'd6250) begin
                                difficulty_phase <= difficulty_sum - 13'd6250;
                                speed_q <= speed_q + 5'd1;
                            end else difficulty_phase <= difficulty_sum;
                        end
                    end
                end
                default: state <= WAITING;
            endcase
        end
    end

    // Optional camera rotation: inverse transform of raster coordinates.
    // Angle has 256 positions; one step/frame is about 84 degrees/second.
    // Coefficients are signed Q8 (1.0 = 256). No hardware multipliers.
    reg rotate_meta, rotate_sync;
    reg fast_meta, fast_sync, fast_mode;
    reg rotation_active;
    reg [7:0] camera_angle;
    reg camera_reverse;
    reg background_swap;
    // Count obstacle travel instead of seconds: each speed increase shortens
    // both event types' expected real-time interval automatically.
    reg [8:0] event_distance;
    localparam [8:0] EVENT_DISTANCE_0 = 9'd180;
    localparam [8:0] EVENT_DISTANCE_1 = 9'd270;
    localparam [8:0] EVENT_DISTANCE_2 = 9'd360;
    localparam [8:0] EVENT_DISTANCE_3 = 9'd450;
    // Use two LFSR bits for the distance and another bit for the event type.
    reg [8:0] random_distance;
    always @* begin
        case (lfsr[3:2])
            2'd0: random_distance = EVENT_DISTANCE_0;
            2'd1: random_distance = EVENT_DISTANCE_1;
            2'd2: random_distance = EVENT_DISTANCE_2;
            default: random_distance = EVENT_DISTANCE_3;
        endcase
    end
    wire reverse_event = rotate_sync && lfsr[4];
    always @(posedge clk) begin
        if (!rst_n) begin
            rotate_meta <= 1'b0;
            rotate_sync <= 1'b0;
            fast_meta <= 1'b0;
            fast_sync <= 1'b0;
            fast_mode <= 1'b0;
            rotation_active <= 1'b0;
            camera_angle <= 8'd0;
            camera_reverse <= 1'b0;
            background_swap <= 1'b0;
            event_distance <= EVENT_DISTANCE_0;
        end else begin
            rotate_meta <= ui_in[6];
            rotate_sync <= rotate_meta;
            fast_meta <= ui_in[7];
            fast_sync <= fast_meta;
            // Only change angle in vertical blanking.
            if (frame_tick) begin
                rotation_active <= rotate_sync;
                fast_mode <= fast_sync;
                if (!rotate_sync || ((state != PLAYING) && any_pressed && restart_armed))
                    camera_angle <= 8'd0;
                else if (ena && state == PLAYING)
                    camera_angle <= camera_reverse ? camera_angle - 8'd1 : camera_angle + 8'd1;

                // Restart with the original background and clockwise rotation.
                // First event delay is also pseudo-random. No angle jump on reversal.
                if (ena && ((state == WAITING) || (state == LOST)) &&
                    any_pressed && restart_armed) begin
                    camera_reverse <= 1'b0;
                    background_swap <= 1'b0;
                    event_distance <= random_distance;
                end else if (ena && (state == PLAYING) &&
                             (!collision || invincible)) begin
                    // step is the shared integer radial displacement this frame.
                    // No second speed counter or additional PRNG is needed.
                    if (event_distance <= step) begin
                        event_distance <= random_distance;
                        if (reverse_event)
                            camera_reverse <= !camera_reverse;
                        else
                            background_swap <= !background_swap;
                    end else begin
                        event_distance <= event_distance - step;
                    end
                end
            end
        end
    end

    function signed [9:0] quarter_sine;
        input [6:0] index;
        begin
            case (index)
                7'd0: quarter_sine = 10'sd0;
                7'd1: quarter_sine = 10'sd6;
                7'd2: quarter_sine = 10'sd13;
                7'd3: quarter_sine = 10'sd19;
                7'd4: quarter_sine = 10'sd25;
                7'd5: quarter_sine = 10'sd31;
                7'd6: quarter_sine = 10'sd38;
                7'd7: quarter_sine = 10'sd44;
                7'd8: quarter_sine = 10'sd50;
                7'd9: quarter_sine = 10'sd56;
                7'd10: quarter_sine = 10'sd62;
                7'd11: quarter_sine = 10'sd68;
                7'd12: quarter_sine = 10'sd74;
                7'd13: quarter_sine = 10'sd80;
                7'd14: quarter_sine = 10'sd86;
                7'd15: quarter_sine = 10'sd92;
                7'd16: quarter_sine = 10'sd98;
                7'd17: quarter_sine = 10'sd104;
                7'd18: quarter_sine = 10'sd109;
                7'd19: quarter_sine = 10'sd115;
                7'd20: quarter_sine = 10'sd121;
                7'd21: quarter_sine = 10'sd126;
                7'd22: quarter_sine = 10'sd132;
                7'd23: quarter_sine = 10'sd137;
                7'd24: quarter_sine = 10'sd142;
                7'd25: quarter_sine = 10'sd147;
                7'd26: quarter_sine = 10'sd152;
                7'd27: quarter_sine = 10'sd157;
                7'd28: quarter_sine = 10'sd162;
                7'd29: quarter_sine = 10'sd167;
                7'd30: quarter_sine = 10'sd172;
                7'd31: quarter_sine = 10'sd177;
                7'd32: quarter_sine = 10'sd181;
                7'd33: quarter_sine = 10'sd185;
                7'd34: quarter_sine = 10'sd190;
                7'd35: quarter_sine = 10'sd194;
                7'd36: quarter_sine = 10'sd198;
                7'd37: quarter_sine = 10'sd202;
                7'd38: quarter_sine = 10'sd206;
                7'd39: quarter_sine = 10'sd209;
                7'd40: quarter_sine = 10'sd213;
                7'd41: quarter_sine = 10'sd216;
                7'd42: quarter_sine = 10'sd220;
                7'd43: quarter_sine = 10'sd223;
                7'd44: quarter_sine = 10'sd226;
                7'd45: quarter_sine = 10'sd229;
                7'd46: quarter_sine = 10'sd231;
                7'd47: quarter_sine = 10'sd234;
                7'd48: quarter_sine = 10'sd237;
                7'd49: quarter_sine = 10'sd239;
                7'd50: quarter_sine = 10'sd241;
                7'd51: quarter_sine = 10'sd243;
                7'd52: quarter_sine = 10'sd245;
                7'd53: quarter_sine = 10'sd247;
                7'd54: quarter_sine = 10'sd248;
                7'd55: quarter_sine = 10'sd250;
                7'd56: quarter_sine = 10'sd251;
                7'd57: quarter_sine = 10'sd252;
                7'd58: quarter_sine = 10'sd253;
                7'd59: quarter_sine = 10'sd254;
                7'd60: quarter_sine = 10'sd255;
                7'd61: quarter_sine = 10'sd255;
                7'd62: quarter_sine = 10'sd256;
                7'd63: quarter_sine = 10'sd256;
                7'd64: quarter_sine = 10'sd256;
                default: quarter_sine = 10'sd0;
            endcase
        end
    endfunction

    function signed [9:0] sin_q8;
        input [7:0] angle;
        reg [6:0] index;
        reg signed [9:0] magnitude;
        begin
            index = angle[6] ? (7'd64 - {1'b0, angle[5:0]}) : {1'b0, angle[5:0]};
            magnitude = quarter_sine(index);
            sin_q8 = angle[7] ? -magnitude : magnitude;
        end
    endfunction

    // Rotation coefficients are registers loaded from a single sine table
    // during vertical blanking (camera_angle only changes at frame_tick, v=490).
    // The table input is camera_angle + k*64 (only bits [7:6] change):
    //   k=0: sin, k=1: cos, k=2: -sin, k=3: -cos.
    reg signed [9:0] c_reg, s_reg;
    reg [1:0] lut_k;
    always @* begin
        case (v_count[1:0])
            2'd3:    lut_k = h_count[0] ? 2'd2 : 2'd3;  // v=491: -s, -c
            2'd1:    lut_k = h_count[0] ? 2'd1 : 2'd2;  // v=493:  c, -s
            default: lut_k = h_count[0] ? 2'd0 : 2'd1;  // v=494:  s,  c
        endcase
    end
    wire signed [9:0] lut_out = sin_q8({camera_angle[7:6] + lut_k, camera_angle[5:0]});
    wire coeff_line = (v_count == 10'd491) || (v_count == 10'd493) || (v_count == 10'd494);
    always @(posedge clk) begin
        if (!rst_n) begin
            c_reg <= 10'sd256; s_reg <= 10'sd0;
        end else if (coeff_line && (h_count[9:1] == 9'd0)) begin
            if (h_count[0]) s_reg <= lut_out;
            else            c_reg <= lut_out;
        end
    end
    wire signed [18:0] s = {{9{s_reg[9]}}, s_reg};
    wire signed [18:0] c = {{9{c_reg[9]}}, c_reg};

    // x' = c*x + s*y, y' = -s*x + c*y (Q8).
    // The raster origin (x=-320, y=-240) is accumulated with the pixel adders
    // during blanking instead of four dedicated wide adders:
    //   v=492: 320 steps with (c,s) = (-cos,-sin): x' += -cos, y' += +sin
    //   v=493: 240 steps with (c,s) = (-sin, cos): x' += -sin, y' += -cos
    //   v=494: copy the result to line_x/line_y, used as the v=0 line start.
    // The result is bit-identical to the former combinational origin.

    // Counter-based visible area, independent of display_on latency.
    // Re-anchor at x=0 even if the controller registers its blanking signal.
    wire visible_xy = (h_count < 10'd640) && (v_count < 10'd480);
    wire active_rows = (v_count < 10'd480);
    wire step2 = fast_mode && active_rows;
    wire signed [18:0] dc = step2 ? (c <<< 1) : c;
    wire signed [18:0] ds = step2 ? (s <<< 1) : s;
    reg signed [18:0] line_x, line_y, pixel_x, pixel_y;
    // In 2x2 mode, odd scanlines reuse the preceding even line origin.
    wire repeat_line = fast_mode && v_count[0];
    wire reuse_line = (v_count == 10'd0) || repeat_line;
    wire signed [18:0] start_x = reuse_line ? line_x : line_x + ds;
    wire signed [18:0] start_y = reuse_line ? line_y : line_y + dc;
    wire signed [18:0] rotated_x_q = (h_count == 10'd0) ? start_x : pixel_x;
    wire signed [18:0] rotated_y_q = (h_count == 10'd0) ? start_y : pixel_y;
    wire origin_step = ((v_count == 10'd492) && (h_count < 10'd320)) ||
                       ((v_count == 10'd493) && (h_count >= 10'd2) && (h_count < 10'd242));
    always @(posedge clk) begin
        if (!rst_n) begin
            line_x <= 19'sd0; line_y <= 19'sd0;
            pixel_x <= 19'sd0; pixel_y <= 19'sd0;
        end else if (active_rows) begin
            if (rotation_active) begin
                if (h_count == 10'd0) begin
                    line_x <= start_x; line_y <= start_y;
                    pixel_x <= fast_mode ? start_x : start_x + c;
                    pixel_y <= fast_mode ? start_y : start_y - s;
                end else if ((h_count < 10'd640) && (!fast_mode || h_count[0])) begin
                    pixel_x <= pixel_x + dc;
                    pixel_y <= pixel_y - ds;
                end
            end
        end else if ((v_count == 10'd491) && (h_count == 10'd2)) begin
            pixel_x <= 19'sd0; pixel_y <= 19'sd0;
        end else if (origin_step) begin
            pixel_x <= pixel_x + dc;
            pixel_y <= pixel_y - ds;
        end else if ((v_count == 10'd494) && (h_count == 10'd2)) begin
            line_x <= pixel_x; line_y <= pixel_y;
        end
    end

    // V7 geometry and signed sprite widths retained. Keep inactive coordinates
    // stable during blanking. In lightweight mode sample a 2x2 pixel block.
    wire [9:0] sample_h = {h_count[9:1], h_count[0] & !fast_mode};
    wire [9:0] sample_v = {v_count[9:1], v_count[0] & !fast_mode};
    wire signed [10:0] raw_x = $signed({1'b0, sample_h}) - 11'sd320;
    wire signed [10:0] raw_y = $signed({1'b0, sample_v}) - 11'sd240;
    wire signed [10:0] x = !visible_xy ? 11'sd0 :
                           rotation_active ? $signed(rotated_x_q[18:8]) : raw_x;
    wire signed [10:0] y = !visible_xy ? 11'sd0 :
                           rotation_active ? $signed(rotated_y_q[18:8]) : raw_y;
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
    wire obstacle = ((radius >= {2'b0,wall0}) && (radius < {2'b0,wall0}+11'd12) && mask0[sector]) |
                    ((radius >= {2'b0,wall1}) && (radius < {2'b0,wall1}+11'd12) && mask1[sector]) |
                    ((radius >= {2'b0,wall2}) && (radius < {2'b0,wall2}+11'd12) && mask2[sector]);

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
    wire signed [12:0] sx_full = $signed({{2{x[10]}}, x}) - $signed({{2{px[10]}}, px});
    wire signed [12:0] sy_full = $signed({{2{y[10]}}, y}) - $signed({{2{py[10]}}, py});
    // The sprite fits in |sx|,|sy| <= 7: reject far pixels (|d| >= 16), then
    // do the rotation/compare on 7 bits (|sums| < 32, no overflow).
    wire near = (sx_full[12:4] == {9{sx_full[12]}}) && (sy_full[12:4] == {9{sy_full[12]}});
    wire signed [6:0] sx = sx_full[6:0];
    wire signed [6:0] sy = sy_full[6:0];
    reg signed [6:0] forward, side;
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
    wire signed [6:0] side_mag = (side < 7'sd0) ? -side : side;
    wire player_pixel = near && (forward >= -7'sd7) && (forward <= 7'sd7) &&
                        (side_mag <= ((7'sd7 - forward) >>> 1));

    // Three seven-segment positions: integer obstacle score.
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
    // Three 32-pixel slots aligned to powers of two: no division or muxed
    // coordinate subtraction. Blank leading zeroes; keep the units digit.
    wire hud_area = (h_count >= 10'd544) && (h_count < 10'd640) &&
                    (v_count >= 10'd12) && (v_count < 10'd48);
    wire [4:0] hx = h_count[4:0];
    wire [5:0] hy = v_count[5:0] - 6'd12;
    reg [3:0] hud_digit;
    always @* begin
        case (h_count[6:5])
            2'd1: hud_digit = (hundreds == 4'd0) ? 4'd15 : hundreds;
            2'd2: hud_digit = ((hundreds == 4'd0) && (tens == 4'd0)) ? 4'd15 : tens;
            2'd3: hud_digit = ones;
            default: hud_digit = 4'd15;
        endcase
    end
    wire [6:0] seg = segments(hud_digit);
    wire digit_pixel = hud_area && (
        (seg[6] && hx>=5'd4 && hx<5'd20 && hy<6'd4) |
        (seg[5] && hx>=5'd20 && hx<5'd24 && hy>=6'd4 && hy<6'd16) |
        (seg[4] && hx>=5'd20 && hx<5'd24 && hy>=6'd20 && hy<6'd32) |
        (seg[3] && hx>=5'd4 && hx<5'd20 && hy>=6'd32 && hy<6'd36) |
        (seg[2] && hx<5'd4 && hy>=6'd20 && hy<6'd32) |
        (seg[1] && hx<5'd4 && hy>=6'd4 && hy<6'd16) |
        (seg[0] && hx>=5'd4 && hx<5'd20 && hy>=6'd16 && hy<6'd20));

    // RGB 2 bits per channel, generated directly from geometry each pixel.
    reg [1:0] red, green, blue;
    always @(posedge clk) begin
        if (!rst_n || !ena || !visible_xy) begin
            {red,green,blue} <= 6'b000000;
        end else if (digit_pixel) begin
            {red,green,blue} <= (state == LOST) ? 6'b110000 : 6'b111111;
        end else if (hud_area) begin
            {red,green,blue} <= 6'b000000;
        end else if (player_pixel) begin
            {red,green,blue} <= invincible ? 6'b001111 : 6'b111110;
        end else if (hub || obstacle) begin
            {red,green,blue} <= (state == LOST) ? 6'b110000 : 6'b111000;
        end else if (sector[0] ^ background_swap) begin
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
    wire _unused_ok = &{1'b0, bright, ui_in[4:2], rotated_x_q[7:0], rotated_y_q[7:0], uio_in};
endmodule
