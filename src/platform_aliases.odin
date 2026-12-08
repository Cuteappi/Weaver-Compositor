// Names from src/platform, as package wc knows them (the seat and libinput state are
// pointers to platform's).
package wc

import "wc:platform"

Session                 :: platform.Session
session_init            :: platform.session_init
session_shutdown        :: platform.session_shutdown
session_open_device     :: platform.session_open_device
session_close_device    :: platform.session_close_device
session_switch_vt       :: platform.session_switch_vt
session_fd              :: platform.session_fd
session_dispatch        :: platform.session_dispatch
input_drm_init          :: platform.input_drm_init
input_drm_shutdown      :: platform.input_drm_shutdown
input_drm_fd            :: platform.input_drm_fd
input_drm_suspend       :: platform.input_drm_suspend
input_drm_resume        :: platform.input_drm_resume
input_drm_dispatch      :: platform.input_drm_dispatch
input_motion            :: platform.input_motion
input_button            :: platform.input_button
input_scroll            :: platform.input_scroll
input_key               :: platform.input_key
mod_state               :: platform.mod_state
dup_cloexec             :: platform.dup_cloexec
drm_open                :: platform.drm_open
drm_close               :: platform.drm_close
syncobj_import          :: platform.syncobj_import
syncobj_destroy         :: platform.syncobj_destroy
syncobj_point_signaled  :: platform.syncobj_point_signaled
syncobj_eventfd         :: platform.syncobj_eventfd
syncobj_signal_with     :: platform.syncobj_signal_with
dmabuf_export_sync_file :: platform.dmabuf_export_sync_file
makedev                 :: platform.makedev

session   := &platform.session
input_drm := &platform.input_drm
