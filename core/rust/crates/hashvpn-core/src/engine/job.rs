//! Windows Job Object guard: KILL_ON_JOB_CLOSE ensures the sing-box
//! child dies with its owner (helper process or the FFI host), so an
//! orphaned sing-box can never leave a TUN interface/routes behind.

use std::process::Child;

#[cfg(windows)]
pub fn guard_child(child: &mut Child) -> bool {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
        SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };

    unsafe {
        let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
        if job.is_null() {
            return false;
        }
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let ok = SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            &info as *const _ as *const _,
            std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        );
        if ok == 0 {
            CloseHandle(job);
            return false;
        }
        let assigned = AssignProcessToJobObject(job, child.as_raw_handle() as _);
        // Keep the job handle open for the lifetime of THIS process —
        // closing it would kill the child immediately. It is reclaimed
        // automatically when the owner process exits.
        let _ = assigned;
        true
    }
}

#[cfg(not(windows))]
pub fn guard_child(_child: &mut Child) -> bool {
    false
}
