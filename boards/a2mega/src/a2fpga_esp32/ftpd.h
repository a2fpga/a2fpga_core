/* ftpd.h — passive-mode FTP server for the SD card (port of the BL616 ftpd) */
#ifndef FTPD_H
#define FTPD_H

#ifdef __cplusplus
extern "C" {
#endif

/* Start the FTP listener task (waits internally for WiFi to be up). */
void ftpd_init(void);

/* The disk task calls these around a change of what is mounted at /sdcard
 * (USB stick or the flash volume). Sessions open at that point are hung up. */
void ftpd_storage_swap_begin(void);
void ftpd_storage_swap_end(void);

#ifdef __cplusplus
}
#endif

#endif /* FTPD_H */
