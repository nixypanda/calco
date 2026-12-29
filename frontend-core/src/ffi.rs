//! The C interface a native shell calls. Every value crosses as bincode, in the types `typegen`
//! writes.
use crate::CalCo;
use crux_core::{
    Core,
    bridge::{Bridge, EffectId},
};

pub struct Handle(Bridge<CalCo>);

/// Bytes owned by the core until `calco_free`. A null `data` means the input was unreadable.
#[repr(C)]
pub struct Bytes {
    data: *mut u8,
    len: usize,
    capacity: usize,
}

impl Bytes {
    fn from<E>(result: Result<(), E>, buffer: Vec<u8>) -> Self {
        let mut buffer = std::mem::ManuallyDrop::new(buffer);
        Self {
            data: if result.is_ok() {
                buffer.as_mut_ptr()
            } else {
                std::ptr::null_mut()
            },
            len: buffer.len(),
            capacity: buffer.capacity(),
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn calco_new() -> *mut Handle {
    Box::into_raw(Box::new(Handle(Bridge::new(Core::new()))))
}

/// # Safety
/// `handle` comes from `calco_new` and isn't used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn calco_drop(handle: *mut Handle) {
    drop(unsafe { Box::from_raw(handle) });
}

/// # Safety
/// `handle` is live and `data` points to `len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn calco_update(handle: *const Handle, data: *const u8, len: usize) -> Bytes {
    let (core, input) = unsafe { (&(*handle).0, std::slice::from_raw_parts(data, len)) };
    let mut out = Vec::new();
    Bytes::from(core.update(input, &mut out), out)
}

/// # Safety
/// As `calco_update`. `id` belongs to a request that still waits for an answer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn calco_resolve(
    handle: *const Handle,
    id: u32,
    data: *const u8,
    len: usize,
) -> Bytes {
    let (core, input) = unsafe { (&(*handle).0, std::slice::from_raw_parts(data, len)) };
    let mut out = Vec::new();
    Bytes::from(core.resolve(EffectId(id), input, &mut out), out)
}

/// # Safety
/// `handle` is live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn calco_view(handle: *const Handle) -> Bytes {
    let mut out = Vec::new();
    Bytes::from(unsafe { &(*handle).0 }.view(&mut out), out)
}

/// # Safety
/// `bytes` comes from this interface and isn't used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn calco_free(bytes: Bytes) {
    if !bytes.data.is_null() {
        drop(unsafe { Vec::from_raw_parts(bytes.data, bytes.len, bytes.capacity) });
    }
}
