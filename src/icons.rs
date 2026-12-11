//! The embedded icons.
//!
//! The application icon already lives in the executable's `.rsrc` section via
//! `build.rs`, so it is loaded directly from there instead of embedding a
//! second copy. Each tray ICO carries frames up to 256×256, and only the frame
//! Windows actually draws is decoded into an `HICON`.

use std::ptr;

use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateIconFromResourceEx, DestroyIcon, HICON, IMAGE_ICON, LR_DEFAULTCOLOR, LoadImageW,
};

use crate::windows_integration;

const APP_ICON_RESOURCE_ID: usize = 1;
const TRAY_ICON_LIGHT_ICO: &[u8] = include_bytes!("../assets/tray-light.ico");
const TRAY_ICON_DARK_ICO: &[u8] = include_bytes!("../assets/tray-dark.ico");

const ICO_HEADER_LEN: usize = 6;
const ICO_ENTRY_LEN: usize = 16;
const ICON_RESOURCE_VERSION: u32 = 0x0003_0000;

pub(crate) struct IconHandle(HICON);

impl IconHandle {
    pub(crate) fn as_raw(&self) -> HICON {
        self.0
    }
}

impl Drop for IconHandle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                DestroyIcon(self.0);
            }
        }
    }
}

pub(crate) struct Icons {
    pub(crate) app_large: IconHandle,
    pub(crate) app_small: IconHandle,
    tray_light: IconHandle,
    tray_dark: IconHandle,
}

impl Icons {
    pub(crate) fn load() -> Self {
        let sizes = windows_integration::icon_sizes();
        Self {
            app_large: load_app_icon(sizes.large),
            app_small: load_app_icon(sizes.small),
            tray_light: decode_icon(TRAY_ICON_LIGHT_ICO, sizes.small),
            tray_dark: decode_icon(TRAY_ICON_DARK_ICO, sizes.small),
        }
    }

    pub(crate) fn tray(&self, dark_mode: bool) -> HICON {
        if dark_mode {
            self.tray_dark.as_raw()
        } else {
            self.tray_light.as_raw()
        }
    }
}

fn load_app_icon(size: u32) -> IconHandle {
    let size = i32::try_from(size).expect("icon size should fit in i32");
    let module = unsafe { GetModuleHandleW(ptr::null()) };
    let handle = unsafe {
        LoadImageW(
            module,
            APP_ICON_RESOURCE_ID as *const u16,
            IMAGE_ICON,
            size,
            size,
            LR_DEFAULTCOLOR,
        )
    };
    IconHandle(handle)
}

fn decode_icon(ico: &[u8], size: u32) -> IconHandle {
    let frame = pick_ico_frame(ico, size).expect("embedded icon should be a valid ICO file");
    let size = i32::try_from(size).expect("icon size should fit in i32");
    let frame_len = u32::try_from(frame.len()).expect("icon frame should fit in u32");
    let handle = unsafe {
        CreateIconFromResourceEx(
            frame.as_ptr(),
            frame_len,
            1,
            ICON_RESOURCE_VERSION,
            size,
            size,
            LR_DEFAULTCOLOR,
        )
    };
    assert!(!handle.is_null(), "embedded icon frame should decode");
    IconHandle(handle)
}

/// Picks one frame from an ICO file: the smallest frame at least `size` pixels
/// wide, or the largest one if none is.
fn pick_ico_frame(ico: &[u8], size: u32) -> Option<&[u8]> {
    let count = usize::from(u16::from_le_bytes(ico.get(4..6)?.try_into().ok()?));
    let entries = (0..count)
        .map(|index| {
            let start = ICO_HEADER_LEN + index * ICO_ENTRY_LEN;
            ico.get(start..start + ICO_ENTRY_LEN)
        })
        .collect::<Option<Vec<_>>>()?;
    // A stored width of 0 means 256.
    let width = |entry: &[u8]| match entry[0] {
        0 => 256,
        width => u32::from(width),
    };
    let entry = entries
        .iter()
        .filter(|entry| width(entry) >= size)
        .min_by_key(|entry| width(entry))
        .or_else(|| entries.iter().max_by_key(|entry| width(entry)))?;

    let len = usize::try_from(u32::from_le_bytes(entry[8..12].try_into().ok()?)).ok()?;
    let offset = usize::try_from(u32::from_le_bytes(entry[12..16].try_into().ok()?)).ok()?;
    ico.get(offset..offset.checked_add(len)?)
}

#[cfg(test)]
mod tests {
    use std::mem;

    use windows_sys::Win32::Graphics::Gdi::{BITMAP, DeleteObject, GetObjectW};
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetIconInfo, ICONINFO};

    use super::{
        IconHandle, TRAY_ICON_DARK_ICO, TRAY_ICON_LIGHT_ICO, decode_icon, load_app_icon,
        pick_ico_frame,
    };

    /// An ICO file whose frames are the given widths, each with one byte of
    /// fake data equal to its width.
    fn fake_ico(widths: &[u8]) -> Vec<u8> {
        let mut ico = vec![0, 0, 1, 0, widths.len() as u8, 0];
        let data_start = 6 + 16 * widths.len();
        for (index, &width) in widths.iter().enumerate() {
            ico.extend_from_slice(&[width, width, 0, 0, 1, 0, 32, 0]);
            ico.extend_from_slice(&1u32.to_le_bytes());
            ico.extend_from_slice(&((data_start + index) as u32).to_le_bytes());
        }
        ico.extend_from_slice(widths);
        ico
    }

    fn picked_byte(ico: &[u8], size: u32) -> u8 {
        let frame = pick_ico_frame(ico, size).expect("frame");
        assert_eq!(frame.len(), 1);
        frame[0]
    }

    fn assert_icon_size(icon: &IconHandle, expected: u32) {
        assert!(!icon.as_raw().is_null());
        let mut info = ICONINFO::default();
        assert_ne!(unsafe { GetIconInfo(icon.as_raw(), &mut info) }, 0);
        let mut bitmap = BITMAP::default();
        let bytes = unsafe {
            GetObjectW(
                info.hbmColor,
                mem::size_of::<BITMAP>() as i32,
                (&raw mut bitmap).cast(),
            )
        };
        unsafe {
            if !info.hbmColor.is_null() {
                DeleteObject(info.hbmColor);
            }
            if !info.hbmMask.is_null() {
                DeleteObject(info.hbmMask);
            }
        }
        assert!(bytes > 0);
        assert_eq!(bitmap.bmWidth, expected as i32);
        assert_eq!(bitmap.bmHeight, expected as i32);
    }

    #[test]
    fn picks_the_smallest_frame_that_is_big_enough() {
        let ico = fake_ico(&[16, 32, 48, 0]);
        assert_eq!(picked_byte(&ico, 16), 16);
        assert_eq!(picked_byte(&ico, 20), 32);
        assert_eq!(picked_byte(&ico, 32), 32);
        assert_eq!(picked_byte(&ico, 200), 0);
    }

    #[test]
    fn falls_back_to_the_largest_frame() {
        let ico = fake_ico(&[16, 32]);
        assert_eq!(picked_byte(&ico, 64), 32);
    }

    #[test]
    fn rejects_truncated_files() {
        let ico = fake_ico(&[16, 32]);
        assert_eq!(pick_ico_frame(&ico[..ico.len() - 1], 32), None);
        assert_eq!(pick_ico_frame(&ico[..10], 16), None);
    }

    #[test]
    fn every_embedded_icon_decodes_at_the_requested_size() {
        for size in [16, 20, 24, 32, 48] {
            assert_icon_size(&load_app_icon(size), size);
            for ico in [TRAY_ICON_LIGHT_ICO, TRAY_ICON_DARK_ICO] {
                assert_icon_size(&decode_icon(ico, size), size);
            }
        }
    }
}
