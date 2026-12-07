// a2mega PSRAM test, Tang Mega 138K SOM (GW5AST-138B): CK 90 MHz straight
// from the 50 MHz oscillator (PLL + PLL_INIT, no PLLA on this die);
// controller PROTOCOL 2 (detects the Xccela APS6408L or a HyperRAM at boot).
`define PSRAM_TEST_138B
`define PT_PROTOCOL 2
