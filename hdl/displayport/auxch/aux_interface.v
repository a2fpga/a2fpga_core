///////////////////////////////////////////////////////////////////////////////
// ./src/auxch/aux_interface.v : 
//
// Author: Mike Field <hamster@snap.net.nz>
//
// Part of the DisplayPort_Verlog project - an open implementation of the 
// DisplayPort protocol for FPGA boards. 
//
// See https://github.com/hamsternz/DisplayPort_Verilog for latest versions.
//
///////////////////////////////////////////////////////////////////////////////
// Version |  Notes
// ----------------------------------------------------------------------------
//   1.0   | Initial Release
//
///////////////////////////////////////////////////////////////////////////////
//
// MIT License
// 
// Copyright (c) 2019 Mike Field
// 
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
// 
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
// 
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
//
///////////////////////////////////////////////////////////////////////////////
//
// Want to say thanks?
//
// This design has taken many hours - 3 months of work for the initial VHDL
// design, and another month or so to convert it to Verilog for this release.
//
// I'm more than happy to share it if you can make use of it. It is released
// under the MIT license, so you are not under any onus to say thanks, but....
//
// If you what to say thanks for this design either drop me an email, or how about
// trying PayPal to my email (hamster@snap.net.nz)?
//
//  Educational use - Enough for a beer
//  Hobbyist use    - Enough for a pizza
//  Research use    - Enough to take the family out to dinner
//  Commercial use  - A weeks pay for an engineer (I wish!)
//
///////////////////////////////////////////////////////////////////////////////
`timescale 1ns / 1ps

// REPLY_TIMEOUT_TICKS: how long tx_waiting holds `busy` awaiting a sink
// reply, in half-bit (500 ns) ticks. The historical value 39999 is ~20 ms
// (the "400us" comment below was stale). BLIND_SINK callers shorten this
// to ~400 us so the open-loop FSM walk completes well inside the 0.5 s
// retry watchdog (sim-caught: at 20 ms/transaction the ladder collides
// with the watchdog and never finishes).
module aux_interface #(
    parameter [15:0] REPLY_TIMEOUT_TICKS = 16'd39999,
    // Management clock = 100 MHz >> MGMT_DIV_LOG2 (0 or 1). The half-bit is
    // 500 ns: 50 clocks at 100 MHz, 25 at 50 MHz (still 25 samples per
    // half-bit of a 1 Mbit/s bus). 0 leaves every constant as it was.
    parameter MGMT_DIV_LOG2 = 0
)(
       input        clk,
       output [15:0] debug_pmod,
       //----------------------------
       input        aux_in,
       output reg   aux_out,
       output reg   aux_tri,
       //----------------------------
       input        tx_wr_en,
       input  [7:0] tx_data,
       output       tx_full,
       //----------------------------                                  
       input        rx_rd_en,
       output reg [7:0] rx_data,
       output       rx_empty,
       //----------------------------
       output       busy,
       input        abort,
       output reg   timeout,
       output [5:0] debug_state   // {tx_state, rx_state}
     );

    //----------------------------------------
    // A small fifo to send data from
    //----------------------------------------
    localparam [2:0] tx_idle      = 3'b000; 
    localparam [2:0] tx_sync      = 3'b001;
    localparam [2:0] tx_start     = 3'b010;
    localparam [2:3] tx_send_data = 3'b011;
    localparam [2:0] tx_stop      = 3'b100;
    localparam [2:0] tx_flush     = 3'b101;
    localparam [2:0] tx_waiting   = 3'b110;
    
    reg  [2:0] tx_state = tx_idle;
    reg  [7:0] tx_fifo [31:0];
    reg  [4:0] tx_rd_ptr;
    reg  [4:0] tx_wr_ptr;

    reg [15:0] timeout_count;

    // FIFO empty flags are REGISTERS updated from the same push/pop
    // strobes as the pointers (timing campaign round 2, cone (a)): the
    // combinational pointer compare was a 5-stage carry chain hanging off
    // tx_rd_ptr (fanout 131) at the head of every reply-byte enable in
    // aux_channel (+0.07..+0.25 ns at 100 MHz). Bit-identical: the flag
    // registered from the next pointer values equals the compare of the
    // registered pointers on every cycle.
    reg  tx_empty = 1'b1;
    // The FULL flags are registers too (138B clk100 ladder, 2026-10-24):
    // the live `wr_ptr + 1 == rd_ptr` sat in front of the push strobe, so
    // the write pointer's increment and compare headed the 256 FIFO write
    // enables and the empty flag's own adders (tx_wr_ptr -> tx_empty D,
    // 9 cells, +0.01 reported on the 138B gate once the ladder cones were
    // gone). Same invariant as the empty flags: registered from the next
    // pointer values, equal to the compare of the registered pointers on
    // every cycle (rx: the rx_reset branch copies rd into wr, so the next
    // value is `rd + 1 == rd` = 0).
    reg  tx_full_i = 1'b0;
    reg  [7:0] tx_rd_data;
    reg  tx_rd_en;
    
    reg  snoop;
    
    reg        [7:0] bit_counter;
    localparam [7:0] bit_counter_max = (8'd50 >> MGMT_DIV_LOG2) - 8'd1;
    localparam [5:0] RX_HALFBIT_MAX  = (6'd50 >> MGMT_DIV_LOG2) - 6'd1;
    localparam [5:0] RX_RESYNC       = 6'd25 >> MGMT_DIV_LOG2;   // lands the sample mid half-bit

    reg [15:0] data_sr;
    reg [15:0] busy_sr;
    
    localparam [2:0] rx_waiting        = 3'b000;
    localparam [2:0] rx_receiving_data = 3'b001;
    localparam [2:0] rx_done           = 3'b010;
    reg  [2:0] rx_state;
    assign debug_state = {tx_state, rx_state};
    reg  [7:0] rx_fifo [31:0];
    reg  [4:0] rx_wr_ptr;
    reg  [4:0] rx_rd_ptr;
    reg  rx_reset;
    reg  rx_empty_i = 1'b1;   // registered, see tx_empty
    reg  rx_full = 1'b0;
    reg [7:0] rx_wr_data;
    reg rx_wr_en;

    reg [5:0]  rx_count;
    reg [15:0] rx_buffer;
    reg [15:0] rx_bits;
    reg        rx_a_bit;
    reg        rx_last;
    reg        rx_synced;
    reg        rx_meta;   // TODO: Need to set ASYNCREG attribute
    reg        rx_finished;
    reg [9:0]  rx_holdoff;
    reg [3:0]   debug_pmod_high;

initial begin
    aux_out   = 1'b0;
    aux_tri   = 1'b1;
    rx_data   = 8'b0;
    timeout   = 1'b0;
 
    tx_state = tx_idle;
    tx_rd_ptr        = 4'b0000;
    tx_wr_ptr        = 4'b0000;
    timeout_count    = 16'b0;
    tx_rd_data       = 8'b0;
    tx_rd_en         = 1'b0;

    snoop            = 1'b0;

    bit_counter  = 8'b0;

    data_sr    = 16'b0;
    busy_sr    = 16'b0;

    rx_state        = rx_waiting;
    rx_wr_ptr       = 5'b0;
    rx_rd_ptr       = 5'b0;
    rx_reset        = 1'b0;
    rx_wr_data      = 8'b0;
    rx_wr_en        = 1'b0;

    rx_wr_data      = 8'b0;
    rx_wr_en        = 1'b0;
    rx_count        = 6'b0;
    rx_buffer       = 16'b0;
    rx_bits         = 16'b0;

    rx_a_bit        = 1'b0;
    rx_last         = 1'b0;
    rx_synced       = 1'b0;
    rx_meta         = 1'b0;
    rx_finished     = 1'b0;
    rx_holdoff      = 10'b0;
    debug_pmod_high = 4'b0000;
end
    // debug_pmod repurposed (was FSM-state, superseded/unconnected):
    // {sync-pattern hits, accepted RX bytes} — wrapping 4-bit counters.
    // Discriminates 'sync never matches' vs 'sync ok, bytes rejected'
    // vs 'decode fully working' at the telemetry level.
    reg [3:0] dbg_sync_cnt = 4'd0;
    reg [3:0] dbg_byte_cnt = 4'd0;
    reg [7:0] dbg_last_byte = 8'd0;
    reg [2:0] rx_state_d   = 3'b000;
    always @(posedge clk) begin
        rx_state_d <= rx_state;
        if (rx_state == rx_receiving_data && rx_state_d != rx_receiving_data)
            dbg_sync_cnt <= dbg_sync_cnt + 4'd1;
        if (rx_wr_en) begin
            dbg_byte_cnt  <= dbg_byte_cnt + 4'd1;
            dbg_last_byte <= rx_wr_data;
        end
    end
    assign debug_pmod = {dbg_last_byte, dbg_sync_cnt, dbg_byte_cnt};
    
    //--------------------------------------------
    // Async logic for the FIFO state and pointers
    //--------------------------------------------
    // (rx_full / tx_full_i are registers now; see the declaration)
    // push/pop strobes shared by the pointer updates and the empty flags
    wire tx_push = (tx_full_i == 1'b0 && tx_wr_en == 1'b1);
    wire tx_pop  = (tx_empty  == 1'b0 && tx_rd_en == 1'b1);
    wire rx_push = (rx_full   == 1'b0 && rx_wr_en == 1'b1);
    wire rx_pop  = (rx_empty_i == 1'b0 && rx_rd_en == 1'b1);
    assign rx_empty     = rx_empty_i;
    assign tx_full      = tx_full_i;
    assign busy         = ((tx_empty == 1'b1 && tx_state == tx_idle) ? 1'b0 : 1'b1);
  
always @(posedge clk) begin
    //--------------------------------
    // Defaults, overwritten as needed
    //--------------------------------
    tx_rd_en <= 1'b0;
    rx_reset <= 1'b0;
    timeout  <= 1'b0;

    //---------------------------------
    // Is it time to send the next bit?
    //---------------------------------
    if(bit_counter == bit_counter_max) begin
     
        bit_counter <= 8'h00;            
        aux_out     <= data_sr[15];
        aux_tri     <= ~busy_sr[15];
        data_sr     <= { data_sr[14:0], 1'b0 };
        busy_sr     <= { busy_sr[14:0], 1'b0 };
        //-------------------------------------------------
        // Logic to signal the RX module ignore the data we
        // are actually sending for 10 cycles. This is safe 
        // as the sync pattern is quite long.
        //-----------------------------------------
        if(tx_state == tx_waiting) begin 
            rx_holdoff <= {rx_holdoff[8:0], 1'b0};
        end else begin
            rx_holdoff <= 10'h3FF;
        end

        //------------------------------------------------
        // Debug signals that are presented to the outside
        //------------------------------------------------
        case(tx_state)
            tx_idle:      debug_pmod_high <= 4'h0;  
            tx_sync:      debug_pmod_high <= 4'h1;
            tx_start:     debug_pmod_high <= 4'h2;
            tx_send_data: debug_pmod_high <= 4'h3;
            tx_stop:      debug_pmod_high <= 4'h4;
            tx_flush:     debug_pmod_high <= 4'h5;
            tx_waiting:   debug_pmod_high <= 4'h6;
            default:      debug_pmod_high <= 4'hA;
        endcase

        //-----------------------------------
        // What to do with with the FSM  state
        // NOTE THAT HAPPENS WHEN BIT 14 OF BUSY_SR 
        // IS ZERO, as BIT 15 WILL JUST BE MOVED INTO
        // THE OUTPUT REGISTERS.
        //-----------------------------------
        if(busy_sr[14] == 1'b0) begin
            case(tx_state)
                tx_idle: begin
                             if(tx_empty == 1'b0) begin
                                 data_sr  <= 16'b0101010101010101;
                                 busy_sr  <= 16'b1111111111111111;
                                 tx_state <= tx_sync;
                             end
                         end
                tx_sync: begin
                             data_sr <= 16'b0101010101010101;
                             busy_sr <= 16'b1111111111111111;
                             tx_state <= tx_start;
                         end
                tx_start: begin
                             //---------------------------------------------------
                              // Just send the start pattern.
                              //
                              // The TX fifo must have something in it to get here.
                              //---------------------------------------------------
                              data_sr <= 16'b1111000000000000;
                              busy_sr <= 16'b1111111100000000;
                              tx_state <= tx_send_data;
                              rx_reset <= 1'b1;
                              tx_rd_en <= 1'b1;
                          end 
                tx_send_data: begin
                                  data_sr <= {tx_rd_data[7], ~tx_rd_data[7], tx_rd_data[6], ~tx_rd_data[6],
                                              tx_rd_data[5], ~tx_rd_data[5], tx_rd_data[4], ~tx_rd_data[4],
                                              tx_rd_data[3], ~tx_rd_data[3], tx_rd_data[2], ~tx_rd_data[2],
                                              tx_rd_data[1], ~tx_rd_data[1], tx_rd_data[0], ~tx_rd_data[0]};
                                  busy_sr <= 16'b1111111111111111;
                                  if(tx_empty == 1'b1) begin
                                     // Send this word, and follow it up with a STOP
                                     tx_state <= tx_stop;
                                  end else begin
                                     // Send this word, and also read the next one from the FIFO
                                     tx_rd_en <= 1'b1;                                  
                                  end
                              end
                tx_stop: begin
                            //----------------------
                            // Send the STOP pattern
                            //----------------------
                            data_sr    <= 16'b1111000000000000;
                            busy_sr    <= 16'b1111111100000000;
                            tx_state   <= tx_flush;
                          end
                tx_flush: begin
                             //-------------------------------------------
                             // Just wait here until we are no longer busy
                             //-------------------------------------------
                             tx_state <= tx_waiting;
                          end 
            endcase
        end
    end else  begin
        //----------------------------------
        // Not time yet to send the next bit
        //----------------------------------
        bit_counter <= bit_counter + 1;
    end
     
    //---------------------------------------------
    // How the RX process indicates that we are now 
    // free to send another transaction
    //---------------------------------------------
    if(tx_state == tx_waiting && rx_finished == 1'b1) begin
        tx_state <= tx_idle;
    end

    //-------------------------------------------
    // Managing the TX FIFO 
    // As soon as a word appears in the FIFO it 
    // is sent. As it takes 8us to send a byte, the 
    // FIFO can be filled quicker than data is sent,
    // ensuring we don't have underrun the TX FIFO 
    // and send a short message.
    //-------------------------------------------
    if(tx_full_i == 1'b0 && tx_wr_en == 1'b1) begin
        tx_fifo[tx_wr_ptr] <= tx_data;
        tx_wr_ptr <= tx_wr_ptr+1;
    end

    if(tx_empty == 1'b0 && tx_rd_en == 1'b1) begin
          tx_rd_data <= tx_fifo[tx_rd_ptr];
          tx_rd_ptr  <= tx_rd_ptr + 1;
    end
    //------------------------------------------------  
    // Managing the RX FIFO 
    //
    // The contents of the FIFO is reset during the TX
    // of a new transaction. Pointer updates are
    // seperated from the data read / writes to allow
    // the reset to work.
    //------------------------------------------------
    if(rx_full == 1'b0 && rx_wr_en == 1'b1) begin
        rx_fifo[rx_wr_ptr] <= rx_wr_data;
    end

    if(rx_empty_i == 1'b0 && rx_rd_en == 1'b1) begin
        rx_data   <= rx_fifo[rx_rd_ptr];
    end

    if(rx_reset == 1'b1) begin
        rx_wr_ptr <= rx_rd_ptr;
    end else  begin
        if(rx_full == 1'b0 && rx_wr_en == 1'b1) begin
          rx_wr_ptr <= rx_wr_ptr+1;
        end

        if(rx_empty_i == 1'b0 && rx_rd_en == 1'b1) begin
           rx_rd_ptr <= rx_rd_ptr + 1;
        end
    end

    // registered empty / full flags (next pointer values; see declaration)
    tx_empty   <= ((tx_wr_ptr + {4'b0, tx_push}) == (tx_rd_ptr + {4'b0, tx_pop}));
    tx_full_i  <= ((tx_wr_ptr + {4'b0, tx_push} + 5'd1) == (tx_rd_ptr + {4'b0, tx_pop}));
    rx_empty_i <= (rx_reset == 1'b1) ? 1'b1 :
                  ((rx_wr_ptr + {4'b0, rx_push}) == (rx_rd_ptr + {4'b0, rx_pop}));
    rx_full    <= (rx_reset == 1'b1) ? 1'b0 :
                  ((rx_wr_ptr + {4'b0, rx_push} + 5'd1) == (rx_rd_ptr + {4'b0, rx_pop}));

    //----------------------------------------
    // Manage the timeout. If it is 
    // waiting for a reply for over 400us) begin
    // signal a timeout to the upper FSM.
    //----------------------------------------
    if(bit_counter == bit_counter_max) begin 
        if(tx_state == tx_waiting && tx_state == tx_waiting) begin 
            if(timeout_count == REPLY_TIMEOUT_TICKS) begin
                tx_state      <= tx_idle;
                timeout       <= 1'b1;
            end else  begin
                timeout_count <= timeout_count + 1;
            end
        end else  begin
            timeout_count <= 0;
        end
    end
    if(abort == 1'b1) begin
        tx_state <= tx_idle;
    end
end

always @(posedge clk) begin
    rx_wr_en    <= 1'b0;
    rx_finished <= 1'b0;
    
    //--------------------------------
    // Is it time to sample a new half-bit?
    //--------------------------------
    if(rx_count == RX_HALFBIT_MAX) begin  
        rx_a_bit <= 1'b1;
        rx_buffer <= { rx_buffer[14:0], rx_synced};
        rx_bits   <= { rx_bits[14:0],   1'b1};
        rx_count <= 5'b00000;
    end else  begin
        rx_count <= rx_count+1;
        rx_a_bit <= 1'b0;
    end
    
    //--------------------------------------
    // Have we just sampled a new half-bit?
    //--------------------------------------
    if(rx_a_bit == 1'b1) begin 
        case(rx_state)
            rx_waiting: begin
                            //---------------------------------------------------
                            // Are we seeing the end of the SYNC/START sequence?
                            //---------------------------------------------------
                            if(rx_buffer == 16'b0101010111110000) begin
                                rx_bits <= 16'h0000;
                                // SQUELCH (2026-08-15): accept a sync only
                                // while a transaction awaits its reply
                                // (`busy`). The un-driven pulled-down pair
                                // idles at zero differential and the
                                // comparator CHATTERS; chatter passes the
                                // Manchester gauntlet often enough to stuff
                                // noise bytes into the RX FIFO, corrupting
                                // the next reply parse (established-state
                                // status polls read garbage lock bits ->
                                // spurious retrain ~1 Hz). Real AUX PHYs
                                // have analog squelch; this is the digital
                                // equivalent.
                                if(rx_holdoff[9] == 1'b0 && busy == 1'b1) begin
                                     //------------------------------------
                                     // Yes, switch to receiving bits, but,
                                     // but only if(the TX modules hasn't
                                     // transmitted for a short while....
                                     //------------------------------------
                                    rx_state <= rx_receiving_data;
                                end
                            end
                        end
            rx_receiving_data: begin
                                    //-------------------------------------------------------
                                    // Have we just received the 16th half-bit of the a byte?
                                    //-------------------------------------------------------
                                    if(rx_bits[15] == 1'b1) begin
                                        rx_bits <= 16'h0000;
                                        //----------------------------------------------
                                        // Are we missing transistions that are required
                                        // for valid data bytes?
                                        //
                                        // Or in other words, is this an error or (more 
                                        // usually) the STOP pattern?
                                        //-----------------------------------------------
                                        if(rx_buffer[15] == rx_buffer[14] || rx_buffer[13] == rx_buffer[12] ||
                                           rx_buffer[11] == rx_buffer[10] || rx_buffer[9]  == rx_buffer[8]  ||
                                           rx_buffer[7]  == rx_buffer[6]  || rx_buffer[5]  == rx_buffer[4]  ||
                                           rx_buffer[3]  == rx_buffer[2]  || rx_buffer[1]  == rx_buffer[0] ) begin
                                           //--------------------------------------------------------
                                           // Yes, We finished receiving data, or truncate any errors
                                           //--------------------------------------------------------
                                            rx_state <= rx_waiting;
                                            if(rx_holdoff[9] == 1'b0) begin
                                                rx_finished <= 1'b1;
                                            end
                                        end else begin
                                            //-------------------------------------------------
                                            // Looks like a valid byte, so write it to the FIFO
                                            //--------------------------------------------------
                                            rx_wr_data <= { rx_buffer[15], rx_buffer[13], rx_buffer[11], rx_buffer[9],
                                                            rx_buffer[7],  rx_buffer[5],  rx_buffer[3],  rx_buffer[1]};
                                            rx_wr_en <= 1'b1;
                                        end
                                    end
                               end
            rx_done:  begin 
                           //  waiting to be reset (so I ignore noise!)
                          rx_state <= rx_done;
                      end 
            default:  begin
                          rx_state <= rx_waiting;
                      end
            endcase
    end
    //-----------------------------------------------
    // Detect the change on the AUX line, and 
    // make sure we sample the data mid-way through
    // the half-bit (e.g 0.25us, 0.75us, 1.25 us...)
    // from when the last transition was seen.
    //----------------------------------------------
    if(rx_synced != rx_last) begin
        rx_count <= RX_RESYNC;
    end
    
    //-----------------------------------------------
    // The transmitted resets the RX FSM when it is
    // sending a request. This is a counter measure
    // against line noise when neigher end is driving
    // the link.
    //-----------------------------------------------
    if(rx_reset == 1'b1) begin
        rx_state <= rx_waiting;
    end
    
    rx_last   <= rx_synced;
    //--------------------------
    // Synchronise the RX signal
    //--------------------------
    rx_synced <= rx_meta;
    snoop     <= rx_meta;
    //------------------------------------------------------
    // This is done to convert Zs or Xs in simulations to 0s
    //------------------------------------------------------
    if(aux_in == 1'b1) begin
        rx_meta <= 1'b1;
    end else  begin
        rx_meta <= 1'b0;
    end
    
    if(abort == 1'b1) begin
        rx_state <= rx_waiting;
    end

end

endmodule
