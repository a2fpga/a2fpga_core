//
// Top module for Tang Nano 20K and A2N20v2 Apple II card
//
// (c) 2023,2024 Ed Anuff <ed@a2fpga.com> 
//
// Permission to use, copy, modify, and/or distribute this software for any
// purpose with or without fee is hereby granted, provided that the above
// copyright notice and this permission notice appear in all copies.
//
// THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
// WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
// MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
// ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
// WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
// ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
// OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
//

`include "datetime.svh"
`include "a2n20v2_profile.vh"

module top #(
    parameter int CLOCK_SPEED_HZ = 54_000_000,
    parameter int MEM_MHZ = CLOCK_SPEED_HZ / 1_000_000,

    parameter bit SCANLINES_ENABLE = 0,
    parameter bit APPLE_SPEAKER_ENABLE = 0,

    parameter bit SUPERSPRITE_ENABLE = `A2_FEATURE_SUPERSPRITE,
    parameter bit [7:0] SUPERSPRITE_ID = 1,
    parameter bit SUPERSPRITE_FORCE_VDP_OVERLAY = 0,

    parameter bit MOCKINGBOARD_ENABLE = `A2_FEATURE_MOCKINGBOARD,
    parameter bit [7:0] MOCKINGBOARD_ID = 2,

    parameter bit SUPERSERIAL_ENABLE = `A2_FEATURE_SUPERSERIAL,
    parameter bit SUPERSERIAL_IRQ_ENABLE = 1,
    parameter bit [7:0] SUPERSERIAL_ID = 3,

    parameter bit CLEAR_APPLE_VIDEO_RAM = 1,    // Clear video ram on startup
    parameter bit HDMI_SLEEP_ENABLE = 1,        // Sleep HDMI output on CPU stop
    parameter bit IRQ_OUT_ENABLE = 1,           // Allow driving IRQ to Apple bus
    parameter bit BUS_DATA_OUT_ENABLE = 1,      // Allow driving data to Apple bus

    // Video generation path:
    //   0 = legacy raster-locked apple_video + vgc (combinational on hdmi_x/y)
    //   1 = pixel_stream_if generators (apple_video_gen + vgc_gen) feeding
    //       direct_display, HDMI-locked but using the new interface
    parameter bit USE_PIXEL_STREAM = 1,

    // direct_display hsync cx offsets used to center each window in the 720px
    // visible area (apple = 560 wide, SHR = 640 wide). These compensate for the
    // generator priming + warmup + CDC latency; tune on hardware against a test
    // pattern until the image is centered.
    parameter [9:0] DD_APPLE_H_START = 72,
    parameter [9:0] DD_VGC_H_START   = 14

) (
    // fpga clocks
    input clk,

    // fpga buttons
    input s1,
    input s2,

    // A2 signals
    input a2_reset_n,
    input a2_phi1,
    input a2_7M,

    // A2Bridge signals
    output [2:0] a2_bridge_sel,
    output a2_bridge_bus_a_oe_n,
    output a2_bridge_bus_d_oe_n,
    output a2_bridge_rd_n,
    output a2_bridge_wr_n,
    inout [7:0] a2_bridge_d,

    // hdmi ports
    output tmds_clk_p,
    output tmds_clk_n,
    output [2:0] tmds_d_p,
    output [2:0] tmds_d_n,

    // leds
    output reg [4:0] led,

    // uart
    output  uart_tx,
    input  uart_rx


);

    wire rst_n = ~s1;

    // Clocks

    wire clk_logic_w;
    wire clk_logic_p_w;
    wire clk_logic_lock_w;
    wire clk_pixel_w;
    wire clk_hdmi_w;
    wire clk_hdmi_lock_w;
    wire hdmi_rst_n_w;
    wire a2_2M;

    // PLL - 54hz from 27
    clk_logic clk_logic_inst (
        .clkout(clk_logic_w),  //output clkout
        .lock(clk_logic_lock_w),  //output lock
        .clkoutp(clk_logic_p_w),  //output clkoutp
        .clkoutd(clk_pixel_w),  //output clkoutd
        .reset(~rst_n),  //input reset
        .clkin(clk)  //input clkin
    );

    // PLL - 135Mhz from 27
    clk_hdmi clk_hdmi_inst (
        .clkout(clk_hdmi_w),  //output clkout
        .lock(clk_hdmi_lock_w),  //output lock
        .reset(~clk_logic_lock_w),  //input reset
        .clkin(clk_pixel_w)  //input clkin
    );

    // Reset

    wire device_reset_n_w = rst_n & clk_logic_lock_w & clk_hdmi_lock_w;

    wire system_reset_n_w = device_reset_n_w & a2_reset_n;

    // Interface to Apple II

    // data and address latches on input

    a2bus_if a2bus_if ();

    wire sleep_w;
    wire data_in_strobe_w;

    wire irq_n_w;

    wire data_out_en_w;
    wire [7:0] data_out_w;

    wire [7:0] a2_bridge_d_buf_w;
    wire [7:0] a2_bridge_d_o_w;
    wire a2_bridge_d_oe_w;

    wire [3:0] dip_switches_n_w;
    wire sw_scanlines_w = !dip_switches_n_w[0];
    wire sw_apple_speaker_w = !dip_switches_n_w[1];
    wire sw_slot_7_w = !dip_switches_n_w[2];

    IOBUF a2_bridge_d_iobuf[7:0] (
        .O  (a2_bridge_d_buf_w),
        .IO (a2_bridge_d),
        .I  (a2_bridge_d_o_w),
        .OEN(!a2_bridge_d_oe_w)
    );

    // No onboard MCU in this build — stub the bus control interface so the
    // shared apple_bus starts immediately and never holds the Apple II reset.
    a2bus_control_if a2bus_control_if();
    assign a2bus_control_if.ready = 1'b1;
    assign a2bus_control_if.reset_hold = 1'b0;

    apple_bus #(
        .CLOCK_SPEED_HZ(CLOCK_SPEED_HZ),
        .BUS_DATA_OUT_ENABLE(BUS_DATA_OUT_ENABLE),
        .IRQ_OUT_ENABLE(IRQ_OUT_ENABLE),
        .INH_OUT_ENABLE(1'b0)
    ) apple_bus (
        .clk_logic_i(clk_logic_w),
        .clk_pixel_i(clk_pixel_w),
        .system_reset_n_i(system_reset_n_w),
        .device_reset_n_i(device_reset_n_w),
        .a2_phi1_i(a2_phi1),
        .a2_q3_i(1'b0),
        .a2_7M_i(a2_7M),

        .a2bus_if(a2bus_if),
        .a2bus_control_if(a2bus_control_if),

        .a2_bridge_sel_o(a2_bridge_sel),
        .a2_bridge_bus_a_oe_n_o(a2_bridge_bus_a_oe_n),
        .a2_bridge_bus_d_oe_n_o(a2_bridge_bus_d_oe_n),
        .a2_bridge_rd_n_o(a2_bridge_rd_n),
        .a2_bridge_wr_n_o(a2_bridge_wr_n),
        .a2_bridge_d_i(a2_bridge_d_buf_w),
        .a2_bridge_d_o(a2_bridge_d_o_w),
        .a2_bridge_d_oe_o(a2_bridge_d_oe_w),

        .data_out_en_i(data_out_en_w),
        .data_out_i(data_out_w),

        .irq_n_i(irq_n_w),
        .inh_n_i(1'b1),

        .dip_switches_n_o(dip_switches_n_w),

        .sleep_o(sleep_w),
        .gs_status_o()
    );

    // Memory

    a2mem_if a2mem_if();

    wire [15:0] video_address_w;
    wire video_bank_w;
    wire video_rd_w;
    wire [31:0] video_data_w;

    wire vgc_active_w;
    wire [12:0] vgc_address_w;
    wire vgc_rd_w;
    wire [31:0] vgc_data_w;

    apple_memory #(
        .VGC_MEMORY(1)
    ) apple_memory (
        .a2bus_if(a2bus_if),
        .a2mem_if(a2mem_if),

        .video_address_i(video_address_w),
        .video_rd_i(video_rd_w),
        .video_data_o(video_data_w),

        .vgc_active_i(vgc_active_w),
        .vgc_address_i(vgc_address_w),
        .vgc_rd_i(vgc_rd_w),
        .vgc_data_o(vgc_data_w)
    );

    // Slots

    slot_if slot_if();
    slotmaker_config_if slotmaker_config_if();

    slotmaker slotmaker (
        .a2bus_if(a2bus_if),
        .a2mem_if(a2mem_if),

        .cfg_if(slotmaker_config_if),

        .slot_if(slot_if)
    );

    assign slotmaker_config_if.slot = 3'b0;
    assign slotmaker_config_if.wr = 1'b0;
    assign slotmaker_config_if.card_i = 8'b0;
    assign slotmaker_config_if.reconfig = 1'b0;

    // Video

    video_control_if video_control_if();
    assign video_control_if.enable = 1'b0;
    assign video_control_if.TEXT_MODE = 1'b0;
    assign video_control_if.MIXED_MODE = 1'b0;
    assign video_control_if.PAGE2 = 1'b0;
    assign video_control_if.HIRES_MODE = 1'b0;
    assign video_control_if.AN3 = 1'b0;
    assign video_control_if.STORE80 = 1'b0;
    assign video_control_if.COL80 = 1'b0;
    assign video_control_if.ALTCHAR = 1'b0;
    assign video_control_if.TEXT_COLOR = 4'b0;
    assign video_control_if.BACKGROUND_COLOR = 4'b0;
    assign video_control_if.BORDER_COLOR = 4'b0;
    assign video_control_if.MONOCHROME_MODE = 1'b0;
    assign video_control_if.MONOCHROME_DHIRES_MODE = 1'b0;
    assign video_control_if.SHRG_MODE = 1'b0;

    // HDMI raster position (driven by the HDMI encoder, clk_pixel domain)
    wire [9:0] hdmi_x;
    wire [9:0] hdmi_y;

    // Apple-side RGB + active that feed the SuperSprite compositor. Driven by
    // either the legacy raster-locked generators (USE_PIXEL_STREAM=0) or the
    // pixel_stream / direct_display generators (USE_PIXEL_STREAM=1).
    wire [7:0] ssp_apple_r_w;
    wire [7:0] ssp_apple_g_w;
    wire [7:0] ssp_apple_b_w;
    wire       ssp_apple_active_w;

    generate if (!USE_PIXEL_STREAM) begin : gen_legacy_video

        // -----------------------------------------------------------------
        // Legacy path: apple_video -> vgc, combinational on hdmi_x/hdmi_y in
        // the clk_pixel domain (the original A2N20v2 pipeline).
        // -----------------------------------------------------------------
        wire apple_vga_active;
        wire [7:0] apple_vga_r;
        wire [7:0] apple_vga_g;
        wire [7:0] apple_vga_b;

        apple_video apple_video (
            .a2bus_if(a2bus_if),
            .a2mem_if(a2mem_if),

            .video_control_if(video_control_if),

            .screen_x_i(hdmi_x),
            .screen_y_i(hdmi_y),

            .video_address_o(video_address_w),
            .video_bank_o(video_bank_w),
            .video_rd_o(video_rd_w),
            .video_data_i(video_data_w),

            .video_active_o(apple_vga_active),
            .video_r_o(apple_vga_r),
            .video_g_o(apple_vga_g),
            .video_b_o(apple_vga_b)
        );

        wire [7:0] vgc_vga_r;
        wire [7:0] vgc_vga_g;
        wire [7:0] vgc_vga_b;

        vgc vgc (
            .a2bus_if(a2bus_if),
            .a2mem_if(a2mem_if),

            .video_control_if(video_control_if),

            .cx_i(hdmi_x),
            .cy_i(hdmi_y),

            .apple_vga_r_i(apple_vga_r),
            .apple_vga_g_i(apple_vga_g),
            .apple_vga_b_i(apple_vga_b),

            .vgc_vga_r_o(vgc_vga_r),
            .vgc_vga_g_o(vgc_vga_g),
            .vgc_vga_b_o(vgc_vga_b),

            .R_o(),
            .G_o(),
            .B_o(),

            .vgc_active_o(vgc_active_w),
            .vgc_address_o(vgc_address_w),
            .vgc_rd_o(vgc_rd_w),
            .vgc_data_i(vgc_data_w)
        );

        assign ssp_apple_r_w      = vgc_vga_r;
        assign ssp_apple_g_w      = vgc_vga_g;
        assign ssp_apple_b_w      = vgc_vga_b;
        assign ssp_apple_active_w = apple_vga_active;

    end else begin : gen_pixel_stream_video

        // -----------------------------------------------------------------
        // Pixel-stream path: apple_video_gen + vgc_gen run on clk_logic
        // (54 MHz) with direct_display supplying pixel_clk_en at the 27 MHz
        // display rate (PIX_CLK_DIV=2). direct_display is HDMI-locked via
        // cx_i/cy_i, so the result is equivalent to the legacy pipeline but
        // through the pixel_stream_if interface. The composited Apple/SHR RGB
        // is CDC'd back to clk_pixel for the SuperSprite compositor.
        // -----------------------------------------------------------------

        // CDC HDMI raster counters into clk_logic (synchronous 2:1 clocks)
        reg [9:0] hdmi_x_logic_r;
        reg [9:0] hdmi_y_logic_r;
        always @(posedge clk_logic_w) begin
            hdmi_x_logic_r <= hdmi_x;
            hdmi_y_logic_r <= hdmi_y;
        end

        // Border color: 4-bit palette index -> RGB444 (Apple II + IIgs palettes)
        wire border_gsp_w = a2bus_if.sw_gs;
        wire [4:0] border_idx_w = {border_gsp_w, a2mem_if.BORDER_COLOR};
        wire [11:0] border_palette_w [0:31];
        assign border_palette_w = '{
            12'h000, 12'h924, 12'h42a, 12'hd4e,
            12'h064, 12'h888, 12'h39e, 12'hcbf,
            12'h450, 12'hc73, 12'h888, 12'hfac,
            12'h3c2, 12'hcd6, 12'h7ec, 12'hfff,
            12'h000, 12'hd03, 12'h009, 12'hd2d,
            12'h072, 12'h555, 12'h22f, 12'h6af,
            12'h850, 12'hf60, 12'haaa, 12'hf98,
            12'h1d0, 12'hff0, 12'h4f9, 12'hfff
        };
        wire [11:0] border_rgb444_w = border_palette_w[border_idx_w];
        // Match the generators' RGB888 formatting ({nibble, 4'h0}) so the
        // border shade is identical to the same palette index drawn inside the
        // active window (otherwise {nibble,nibble} renders a slightly brighter
        // border — visible as a bg/border color mismatch).
        wire [7:0] border_r_w = {border_rgb444_w[11:8], 4'h0};
        wire [7:0] border_g_w = {border_rgb444_w[7:4],  4'h0};
        wire [7:0] border_b_w = {border_rgb444_w[3:0],  4'h0};

        // --- Apple II generator + direct display ---
        pixel_stream_if apple_ps();

        apple_video_gen #(
            .VRAM_READ_LATENCY(2),   // BSRAM (sdpram32)
            .PIXEL_START_TICK(0),    // horizontal centering via direct_display H_GEN_START
            .MODE_LATCH_PER_LINE(0)  // HDMI-locked scan: soft switches once per frame
        ) apple_video_gen (
            .clk_i(clk_logic_w),
            .reset_n_i(system_reset_n_w),

            .a2mem_if(a2mem_if),
            .video_control_if(video_control_if),
            .sw_gs_i(a2bus_if.sw_gs),

            .pixel_stream(apple_ps),

            .video_address_o(video_address_w),
            .video_bank_o(video_bank_w),
            .video_rd_o(video_rd_w),
            .video_data_i(video_data_w),
            .video_ready_i(1'b1)     // BSRAM: FSM waits enough steps for read latency
        );

        wire [7:0] dd_apple_r_w, dd_apple_g_w, dd_apple_b_w;
        direct_display #(
            .PIX_CLK_DIV(2),
            .H_GEN_START(DD_APPLE_H_START)
        ) apple_direct (
            .clk_i(clk_logic_w),
            .reset_n_i(system_reset_n_w),
            .pixel_stream(apple_ps),
            .cx_i(hdmi_x_logic_r),
            .cy_i(hdmi_y_logic_r),
            .border_r_i(border_r_w),
            .border_g_i(border_g_w),
            .border_b_i(border_b_w),
            .video_r_o(dd_apple_r_w),
            .video_g_o(dd_apple_g_w),
            .video_b_o(dd_apple_b_w)
        );

        // --- VGC (Super Hi-Res) generator + direct display ---
        pixel_stream_if vgc_ps();

        // BSRAM read-ready for vgc_gen: it captures one cycle after asserting
        // vgc_rd_o, but sdpram32 has a 2-cycle read latency, so present a ready
        // pulse 2 cycles after the read request.
        reg vgc_rd_d1_r, vgc_rd_d2_r;
        always @(posedge clk_logic_w) begin
            if (!system_reset_n_w) begin
                vgc_rd_d1_r <= 1'b0;
                vgc_rd_d2_r <= 1'b0;
            end else begin
                vgc_rd_d1_r <= vgc_rd_w;
                vgc_rd_d2_r <= vgc_rd_d1_r;
            end
        end

        vgc_gen vgc_gen (
            .clk_i(clk_logic_w),
            .reset_n_i(system_reset_n_w),

            .a2mem_if(a2mem_if),
            .video_control_if(video_control_if),

            .pixel_stream(vgc_ps),

            .vgc_active_o(vgc_active_w),
            .vgc_address_o(vgc_address_w),
            .vgc_rd_o(vgc_rd_w),
            .vgc_data_i(vgc_data_w),
            .vgc_ready_i(vgc_rd_d2_r),
            .dbg_missed_hsync_o()
        );

        wire [7:0] dd_vgc_r_w, dd_vgc_g_w, dd_vgc_b_w;
        direct_display #(
            .PIX_CLK_DIV(2),
            .WINDOW_WIDTH(640),
            .WINDOW_HEIGHT(400),     // 200 * 2
            .H_GEN_START(DD_VGC_H_START)
        ) vgc_direct (
            .clk_i(clk_logic_w),
            .reset_n_i(system_reset_n_w),
            .pixel_stream(vgc_ps),
            .cx_i(hdmi_x_logic_r),
            .cy_i(hdmi_y_logic_r),
            .border_r_i(border_r_w),
            .border_g_i(border_g_w),
            .border_b_i(border_b_w),
            .video_r_o(dd_vgc_r_w),
            .video_g_o(dd_vgc_g_w),
            .video_b_o(dd_vgc_b_w)
        );

        // Select Apple II vs Super Hi-Res, latched once per frame for clean
        // mode transitions (mirrors the GS framebuffer mux).
        reg use_vgc_r;
        always @(posedge clk_logic_w) begin
            if (apple_ps.vsync) use_vgc_r <= a2mem_if.SHRG_MODE;
        end

        wire [7:0] ps_r_w      = use_vgc_r ? dd_vgc_r_w : dd_apple_r_w;
        wire [7:0] ps_g_w      = use_vgc_r ? dd_vgc_g_w : dd_apple_g_w;
        wire [7:0] ps_b_w      = use_vgc_r ? dd_vgc_b_w : dd_apple_b_w;
        wire       ps_active_w = use_vgc_r ? vgc_ps.active : apple_ps.active;

        // Register the composited pixel in clk_logic first, so the clk_pixel
        // sampler below captures a clean single-FF source rather than a deep
        // combinational chain (palette LUT -> active/border mux in
        // direct_display -> Apple/SHR mux here). Collapsing the cross-domain
        // launch path to a flop removes the per-pixel CDC timing hazard that
        // produced faint flicker on high-spatial-frequency content (80-column
        // text); lower-frequency content such as SHR masked it.
        reg [7:0] ps_r_logic_r, ps_g_logic_r, ps_b_logic_r;
        reg       ps_active_logic_r;
        always @(posedge clk_logic_w) begin
            ps_r_logic_r      <= ps_r_w;
            ps_g_logic_r      <= ps_g_w;
            ps_b_logic_r      <= ps_b_w;
            ps_active_logic_r <= ps_active_w;
        end

        // CDC clk_logic -> clk_pixel (synchronous 2:1 clocks)
        reg [7:0] ps_r_pix_r, ps_g_pix_r, ps_b_pix_r;
        reg       ps_active_pix_r;
        always @(posedge clk_pixel_w) begin
            ps_r_pix_r      <= ps_r_logic_r;
            ps_g_pix_r      <= ps_g_logic_r;
            ps_b_pix_r      <= ps_b_logic_r;
            ps_active_pix_r <= ps_active_logic_r;
        end

        assign ssp_apple_r_w      = ps_r_pix_r;
        assign ssp_apple_g_w      = ps_g_pix_r;
        assign ssp_apple_b_w      = ps_b_pix_r;
        assign ssp_apple_active_w = ps_active_pix_r;

    end endgenerate

    // SuperSprite

    wire VDP_OVERLAY_SW;
    wire APPLE_VIDEO_SW;
    wire [0:7] ssp_d_w;
    wire ssp_rd;
    wire [3:0] vdp_r;
    wire [3:0] vdp_g;
    wire [3:0] vdp_b;
    wire vdp_transparent;
    wire vdp_ext_video;
    wire vdp_irq_n;
    wire [9:0] ssp_audio_w;
    wire vdp_unlocked_w;
    wire [3:0] vdp_gmode_w;
    wire scanlines_w;

    wire [7:0] rgb_r_w;
    wire [7:0] rgb_g_w;
    wire [7:0] rgb_b_w;

    f18a_gpu_if f18a_gpu_if();
    assign f18a_gpu_if.running = 1'b0;
    assign f18a_gpu_if.pause_ack = 1'b1;
    assign f18a_gpu_if.vwe = 1'b0;
    assign f18a_gpu_if.vaddr = 14'b0;
    assign f18a_gpu_if.vdout = 8'b0;
    assign f18a_gpu_if.pwe = 1'b0;
    assign f18a_gpu_if.paddr = 6'b0;
    assign f18a_gpu_if.pdout = 12'b0;
    assign f18a_gpu_if.rwe = 1'b0;
    assign f18a_gpu_if.raddr = 13'b0;
    assign f18a_gpu_if.gstatus = 7'b0;

    SuperSprite #(
        .ENABLE(SUPERSPRITE_ENABLE),
        .ID(SUPERSPRITE_ID),
        .FORCE_VDP_OVERLAY(SUPERSPRITE_FORCE_VDP_OVERLAY)
    ) supersprite (
        .a2bus_if(a2bus_if),
        .slot_if(slot_if),

        .data_o(ssp_d_w),
        .rd_en_o(ssp_rd),
        .irq_n_o(vdp_irq_n),

        .screen_x_i(hdmi_x),
        .screen_y_i(hdmi_y),
        .apple_vga_r_i(ssp_apple_r_w),
        .apple_vga_g_i(ssp_apple_g_w),
        .apple_vga_b_i(ssp_apple_b_w),
        .apple_vga_active_i(ssp_apple_active_w),

        .scanlines_i(SCANLINES_ENABLE | sw_scanlines_w),

        .ssp_r_o(rgb_r_w),
        .ssp_g_o(rgb_g_w),
        .ssp_b_o(rgb_b_w),

        .scanlines_o(scanlines_w),

        .vdp_ext_video_o(vdp_ext_video),
        .vdp_unlocked_o(vdp_unlocked_w),
        .vdp_gmode_o(vdp_gmode_w),

        .f18a_gpu_if(f18a_gpu_if),

        .ssp_audio_o(ssp_audio_w)
    );

    // Mockingboard

    wire [7:0] mb_d_w;
    wire mb_rd;
    wire mb_irq_n;
    wire [9:0] mb_audio_l;
    wire [9:0] mb_audio_r;

    Mockingboard #(
        .ENABLE(MOCKINGBOARD_ENABLE),
        .ID(MOCKINGBOARD_ID)
    ) mockingboard (
        .a2bus_if(a2bus_if),  // use system_reset_n
        .slot_if(slot_if),

        .data_o(mb_d_w),
        .rd_en_o(mb_rd),
        .irq_n_o(mb_irq_n),

        .audio_l_o(mb_audio_l),
        .audio_r_o(mb_audio_r)
    );

    // SuperSerial Card

    wire [7:0] ssc_d_w;
    wire ssc_rd;
    wire ssc_irq_n;
    wire ssc_rom_en;

    wire ssc_uart_rx;
    wire ssc_uart_tx;
    assign ssc_uart_rx = uart_rx;
    assign uart_tx = ssc_uart_tx;

    SuperSerial #(
        .CLOCK_SPEED_HZ(CLOCK_SPEED_HZ),
        .ENABLE(SUPERSERIAL_ENABLE),
        .IRQ_ENABLE(SUPERSERIAL_IRQ_ENABLE),
        .ID(SUPERSERIAL_ID)
    ) superserial (
        .a2bus_if(a2bus_if),
        .a2mem_if(a2mem_if),
        .slot_if(slot_if),

        .data_o(ssc_d_w),
        .rd_en_o(ssc_rd),
        .irq_n_o(ssc_irq_n),

        .rom_en_o(ssc_rom_en),
        .uart_rx_i(ssc_uart_rx),
        .uart_tx_o(ssc_uart_tx)
    );

    // Data output

    assign data_out_en_w = ssp_rd || mb_rd || ssc_rd;

    assign data_out_w = ssc_rd ? ssc_d_w :
        ssp_rd ? ssp_d_w : 
        mb_rd ? mb_d_w : 
        a2bus_if.data;

    // Interrupts

    assign irq_n_w = mb_irq_n && vdp_irq_n && ssc_irq_n;

    // Audio

    wire speaker_audio_w;

    apple_speaker apple_speaker (
        .a2bus_if(a2bus_if),
        .enable(APPLE_SPEAKER_ENABLE | sw_apple_speaker_w),
        .speaker_o(speaker_audio_w)
    );


    wire signed [15:0] core_audio_l_w;
    wire signed [15:0] core_audio_r_w;
    // Combine all the audio sources into a single 16-bit signed audio signal
    // Saturating mix (hdl/sound/core_audio_mix.sv): Mockingboard gain is a
    // live select (shift 3 + gain; power-up 2 = << 5 since 2026-11-17, it was
    // quiet beside the DOC), sum clamped.
    core_audio_mix i_audio_mix_l (.sg_i(16'sd0), .ssp_i(ssp_audio_w), .mb_i(mb_audio_l), .mb_gain_i(2'd2), .spk_i(speaker_audio_w), .out_o(core_audio_l_w));
    core_audio_mix i_audio_mix_r (.sg_i(16'sd0), .ssp_i(ssp_audio_w), .mb_i(mb_audio_r), .mb_gain_i(2'd2), .spk_i(speaker_audio_w), .out_o(core_audio_r_w));

    // CDC FIFO to shift audio to the pixel clock domain from the logic clock domain

    wire [15:0] cdc_audio_l;
    wire [15:0] cdc_audio_r;

    cdc_sampling #(
        .WIDTH(16)
    ) audio_cdc_left (
        .rst_n(device_reset_n_w),
        .clk_fast(clk_logic_w),
        .clk_slow(clk_pixel_w),
        .data_in(core_audio_l_w),
        .data_out(cdc_audio_l)
    );

    cdc_sampling #(
        .WIDTH(16)
    ) audio_cdc_right (
        .rst_n(device_reset_n_w),
        .clk_fast(clk_logic_w),
        .clk_slow(clk_pixel_w),
        .data_in(core_audio_r_w),
        .data_out(cdc_audio_r)
    );

    localparam [31:0] aflt_rate = 7_056_000;
    localparam [39:0] acx  = 4258969;
    localparam  [7:0] acx0 = 3;
    localparam  [7:0] acx1 = 3;
    localparam  [7:0] acx2 = 1;
    localparam [23:0] acy0 = -24'd6216759;
    localparam [23:0] acy1 =  24'd6143386;
    localparam [23:0] acy2 = -24'd2023767;

    localparam AUDIO_RATE = 44100;
    localparam AUDIO_BIT_WIDTH = 16;
    wire clk_audio_w;
    audio_timing #(
        .CLK_RATE(CLOCK_SPEED_HZ / 2),
        .AUDIO_RATE(AUDIO_RATE)
    ) audio_timing (
        .reset(~device_reset_n_w),
        .clk(clk_pixel_w),
        .audio_clk(clk_audio_w),
        .i2s_bclk(),
        .i2s_lrclk(),
        .i2s_data_shift_strobe(),
        .i2s_data_load_strobe()
    );

    wire [15:0] audio_sample_word[1:0];
    audio_out #(
        .CLK_RATE(CLOCK_SPEED_HZ / 2),
        .AUDIO_RATE(AUDIO_RATE)
    ) audio_out
    (
        .reset(~device_reset_n_w),
        .clk(clk_pixel_w),

        .flt_rate(aflt_rate),
        .cx(acx),
        .cx0(acx0),
        .cx1(acx1),
        .cx2(acx2),
        .cy0(acy0),
        .cy1(acy1),
        .cy2(acy2),

        .is_signed(1'b1),
        .core_l(cdc_audio_l),
        .core_r(cdc_audio_r),

        .audio_clk(clk_audio_w),
        .audio_l(audio_sample_word[0]),
        .audio_r(audio_sample_word[1])
    );

    // HDMI

    wire scanline_en = scanlines_w && hdmi_y[0];

    reg show_debug_overlay_r = 1'b0;

    wire [7:0] debug_r_w;
    wire [7:0] debug_g_w;
    wire [7:0] debug_b_w;
    DebugOverlay #(
        .VERSION(`BUILD_DATETIME),  // 14-digit timestamp version
        .ENABLE(`A2_INSTR_DEBUG_OVERLAY)
    ) debug_overlay (
        .clk_i          (clk_pixel_w),
        .reset_n (device_reset_n_w),
        .enable_i(show_debug_overlay_r),

        .hex_values ({
            8'h0,       
            8'h0,       
            8'h0,       
            8'h0,       
            8'h0,       
            8'h0,
            8'h0,
            8'h0
        }), 

        .debug_bits_0_i ('0), 
        .debug_bits_1_i ('0),

        .screen_x_i     (hdmi_x),
        .screen_y_i     (hdmi_y),

        .r_i            (scanline_en ? {1'b0, rgb_r_w[7:1]} : rgb_r_w),
        .g_i            (scanline_en ? {1'b0, rgb_g_w[7:1]} : rgb_g_w),
        .b_i            (scanline_en ? {1'b0, rgb_b_w[7:1]} : rgb_b_w),

        .r_o            (debug_r_w),
        .g_o            (debug_g_w),
        .b_o            (debug_b_w)
    );  

    logic [2:0] tmds;
    wire tmdsClk;

    hdmi #(
        .VIDEO_ID_CODE(2),
        .DVI_OUTPUT(0),
        .VIDEO_REFRESH_RATE(59.94),
        .IT_CONTENT(1),
        .AUDIO_RATE(AUDIO_RATE),
        .AUDIO_BIT_WIDTH(AUDIO_BIT_WIDTH),
        .VENDOR_NAME({"Unknown", 8'd0}),  // Must be 8 bytes null-padded 7-bit ASCII
        .PRODUCT_DESCRIPTION({"FPGA", 96'd0}),  // Must be 16 bytes null-padded 7-bit ASCII
        .SOURCE_DEVICE_INFORMATION(8'h00), // See README.md or CTA-861-G for the list of valid codes
        .START_X(0),
        .START_Y(0)
    ) hdmi (
        .clk_pixel_x5(clk_hdmi_w),
        .clk_pixel(clk_pixel_w),
        .clk_audio(clk_audio_w),
        .rgb({
            debug_r_w,
            debug_g_w,
            debug_b_w
        }),
        .reset(~device_reset_n_w),
        .audio_sample_word(audio_sample_word),
        .tmds(tmds),
        .tmds_clock(tmdsClk),
        .cx(hdmi_x),
        .cy(hdmi_y),
        .frame_width(),
        .frame_height(),
        .screen_width(),
        .screen_height()
    );

    // Gowin LVDS output buffer
    ELVDS_TBUF tmds_bufds[3:0] (
        .I({clk_pixel_w, tmds}),
        .O({tmds_clk_p, tmds_d_p}),
        .OB({tmds_clk_n, tmds_d_n}),
        .OEN(sleep_w && HDMI_SLEEP_ENABLE)
    );

    wire s2_debounced_w;
    debounce #(
        .DEBOUNCE_TIME(10000)
    ) debounce_a2reset (
        .clk(clk_logic_w),
        .rst(~device_reset_n_w),
        .i(s2),
        .o(s2_debounced_w)
    );

    reg prev_button_s2 = 1'b0;
    wire button_s2_posedge_w = s2_debounced_w && !prev_button_s2;
    always @(posedge clk_logic_w) begin 
        prev_button_s2 <= s2_debounced_w;
        if (button_s2_posedge_w) begin
            show_debug_overlay_r <= !show_debug_overlay_r;
        end
        //led <= {4'b1111, !picosoc_led};
        //if (!s2) 
        led <= {!a2mem_if.TEXT_MODE, !a2mem_if.SHRG_MODE, !a2mem_if.HIRES_MODE, !a2mem_if.RAMWRT, !a2mem_if.STORE80};
        //if (!s2) led <= {!a2mem_if.TEXT_MODE, !a2mem_if.MIXED_MODE, !a2mem_if.HIRES_MODE, !a2mem_if.RAMWRT, !a2mem_if.STORE80};
        //if (!s2) led <= {!a2mem_if.TEXT_MODE, !a2mem_if.MIXED_MODE, !a2mem_if.HIRES_MODE, !a2mem_if.AN3, !a2mem_if.STORE80};
        //else led <= {!vdp_unlocked_w, ~vdp_gmode_w};
        //else led <= {!vdp_unlocked_w, dip_switches_n_w};
    end


endmodule
