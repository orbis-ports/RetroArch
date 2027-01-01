/* Sony's interfaces as this port uses them: the port's names over orbsdk's declarations, which are orbabi's.
 *
 * The structures and the numbers are the ones that the port has worked with on a PlayStation 4. */
#ifndef ORBIS_SCE_H
#define ORBIS_SCE_H

#include <stddef.h>
#include <stdint.h>

#include <orbabi/libkernel.h>
#include <orbabi/libSceAudioOut.h>
#include <orbabi/libSceKeyboard.h>
#include <orbabi/libSceMouse.h>
#include <orbabi/libSceNet.h>
#include <orbabi/libScePad.h>
#include <orbabi/libSceSysmodule.h>
#include <orbabi/libSceSystemService.h>
#include <orbabi/libSceUserService.h>
#include <orbabi/libSceVideoOut.h>

/* users */
#define ORBIS_USER_SERVICE_MAX_LOGIN_USERS 4
#define ORBIS_USER_SERVICE_USER_ID_SYSTEM  0xFF
#define ORBIS_USER_SERVICE_USER_ID_INVALID (-1)
typedef int32_t OrbisUserServiceUserId;
typedef struct
{
   int32_t userId[ORBIS_USER_SERVICE_MAX_LOGIN_USERS];
} OrbisUserServiceLoginUserIdList;
#define sceUserServiceGetLoginUserIdList(list) sceUserServiceGetLoginUserIdList((list)->userId)

/* modules */
#define ORBIS_SYSMODULE_MOUSE    0x00A9
#define ORBIS_SYSMODULE_KEYBOARD 0x0106

/* sound */
#define ORBIS_AUDIO_OUT_PORT_TYPE_MAIN          0
#define ORBIS_AUDIO_OUT_PARAM_FORMAT_S16_STEREO 1
#define ORBIS_AUDIO_OUT_ERROR_ALREADY_INIT      0x8026000E

/* display */
#define ORBIS_VIDEO_USER_MAIN                      0xFF
#define ORBIS_VIDEO_OUT_BUS_MAIN                   0
#define ORBIS_VIDEO_OUT_PIXEL_FORMAT_A8B8G8R8_SRGB 0x80002200
#define ORBIS_VIDEO_OUT_TILING_MODE_LINEAR         1
#define ORBIS_VIDEO_OUT_ASPECT_RATIO_16_9          0
#define ORBIS_VIDEO_OUT_FLIP_60HZ                  0
#define ORBIS_VIDEO_OUT_FLIP_VSYNC                 1

/* keyboard: the modifiers are the bits of the HID report */
#define ORBIS_KEYBOARD_MOD_LEFT_CTRL   0x01
#define ORBIS_KEYBOARD_MOD_LEFT_SHIFT  0x02
#define ORBIS_KEYBOARD_MOD_LEFT_ALT    0x04
#define ORBIS_KEYBOARD_MOD_LEFT_META   0x08
#define ORBIS_KEYBOARD_MOD_RIGHT_CTRL  0x10
#define ORBIS_KEYBOARD_MOD_RIGHT_SHIFT 0x20
#define ORBIS_KEYBOARD_MOD_RIGHT_ALT   0x40
#define ORBIS_KEYBOARD_MOD_RIGHT_META  0x80
#define ORBIS_KEYBOARD_NUM_LOCK        0x01
#define ORBIS_KEYBOARD_CAPS_LOCK       0x02
#define ORBIS_KEYBOARD_SCROLL_LOCK     0x04

/* pad */
#define ORBIS_PAD_PORT_TYPE_STANDARD   0
#define ORBIS_PAD_ERROR_ALREADY_OPENED 0x80920004
#define ORBIS_PAD_BUTTON_L3        0x000002
#define ORBIS_PAD_BUTTON_R3        0x000004
#define ORBIS_PAD_BUTTON_OPTIONS   0x000008
#define ORBIS_PAD_BUTTON_UP        0x000010
#define ORBIS_PAD_BUTTON_RIGHT     0x000020
#define ORBIS_PAD_BUTTON_DOWN      0x000040
#define ORBIS_PAD_BUTTON_LEFT      0x000080
#define ORBIS_PAD_BUTTON_L2        0x000100
#define ORBIS_PAD_BUTTON_R2        0x000200
#define ORBIS_PAD_BUTTON_L1        0x000400
#define ORBIS_PAD_BUTTON_R1        0x000800
#define ORBIS_PAD_BUTTON_TRIANGLE  0x001000
#define ORBIS_PAD_BUTTON_CIRCLE    0x002000
#define ORBIS_PAD_BUTTON_CROSS     0x004000
#define ORBIS_PAD_BUTTON_SQUARE    0x008000
#define ORBIS_PAD_BUTTON_TOUCH_PAD 0x100000
typedef struct
{
   uint8_t lgMotor, smMotor;
} OrbisPadVibeParam;

#endif
