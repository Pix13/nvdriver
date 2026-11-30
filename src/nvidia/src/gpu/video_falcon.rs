//! Runtime Video & Security Engine Falcon Boot (`NVDEC`, `NVENC0..2`, `SEC2` `0xb6b9`).
//!
//! Boots Light-Secure (LS) Falcon microcode for GV100–Blackwell video/security engines
//! on runlists `1..=5` after ACR WPR authentication, enabling hardware video decode/encode
//! (`NVDEC` `0xc3b0`, `NVENC` `0xc3b7`) and `SEC2` (`0xb6b9`) channel execution.

use crate::gpu::registers::RegisterIo;
use nv_rs_abi::NvStatus;

/// GV100 Falcon register offsets relative to engine base.
pub const FALCON_IRQMCLR: u32 = 0x014;
pub const FALCON_MAILBOX0: u32 = 0x040;
pub const FALCON_MAILBOX1: u32 = 0x044;
pub const FALCON_IDLESTATE: u32 = 0x04c;
pub const FALCON_CPUCTL: u32 = 0x100;
pub const FALCON_BOOTVEC: u32 = 0x104;
pub const FALCON_DMACTL: u32 = 0x10c;
pub const FALCON_SCTL: u32 = 0x240;

pub const FALCON_CPUCTL_STARTCPU: u32 = 1 << 1;
pub const FALCON_CPUCTL_HALTED: u32 = 1 << 4;
pub const FALCON_SCTL_LSMODE: u32 = 1 << 2;

/// Video & security Falcon engines on GV100.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VideoEngine {
    Nvdec0,
    Nvenc0,
    Nvenc1,
    Nvenc2,
    Sec2,
}

impl VideoEngine {
    pub const ALL: [VideoEngine; 5] = [
        VideoEngine::Nvdec0,
        VideoEngine::Nvenc0,
        VideoEngine::Nvenc1,
        VideoEngine::Nvenc2,
        VideoEngine::Sec2,
    ];

    /// BAR0 Falcon base address on GV100 (`_nv046934rm` / `_nv055811rm`).
    pub const fn base(self) -> u32 {
        match self {
            Self::Nvdec0 => 0x0008_4000,
            Self::Nvenc0 => 0x001c_8000,
            Self::Nvenc1 => 0x001c_c000,
            Self::Nvenc2 => 0x001d_0000,
            Self::Sec2 => 0x0008_7000,
        }
    }

    /// RM class ID exposed on GV100.
    pub const fn class_id(self) -> u32 {
        match self {
            Self::Nvdec0 => 0xc3b0,
            Self::Nvenc0 | Self::Nvenc1 | Self::Nvenc2 => 0xc3b7,
            Self::Sec2 => 0xb6b9,
        }
    }

    /// PFIFO runlist ID on GV100.
    pub const fn runlist_id(self) -> u8 {
        match self {
            Self::Nvdec0 => 1,
            Self::Nvenc0 => 2,
            Self::Nvenc1 => 3,
            Self::Nvenc2 => 4,
            Self::Sec2 => 5,
        }
    }

    /// Bit index in `VideoBootReport::ready_mask`.
    pub const fn bit(self) -> u32 {
        1u32 << (self.runlist_id() as u32)
    }
}

/// Summary of runtime video/security Falcon bring-up.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VideoBootReport {
    pub ls_authenticated_mask: u32,
    pub started_mask: u32,
    pub ready_mask: u32,
}

impl VideoBootReport {
    pub const fn empty() -> Self {
        Self {
            ls_authenticated_mask: 0,
            started_mask: 0,
            ready_mask: 0,
        }
    }
}

/// Returns true if ACR has authenticated this Falcon into Light-Secure (LS) mode.
pub fn is_ls_authenticated(
    io: &mut impl RegisterIo,
    engine: VideoEngine,
) -> Result<bool, NvStatus> {
    let sctl = io.read32(engine.base() + FALCON_SCTL)?;
    Ok((sctl & FALCON_SCTL_LSMODE) != 0)
}

/// Starts a Light-Secure (LS) video/security Falcon from `bootvec` and waits for
/// it to exit halt / report ready (bounded poll, never hangs).
pub fn start_ls_falcon(
    io: &mut impl RegisterIo,
    engine: VideoEngine,
    bootvec: u32,
) -> Result<bool, NvStatus> {
    let base = engine.base();
    // Mask interrupts during bootstrap and clear mailbox status.
    io.write32(base + FALCON_IRQMCLR, u32::MAX)?;
    io.write32(base + FALCON_MAILBOX0, 0)?;
    // Disable REQUIRE_CTX so LS microcode can issue boot DMA before a channel context is bound.
    let dmactl = io.read32(base + FALCON_DMACTL)?;
    io.write32(base + FALCON_DMACTL, dmactl & !0x1)?;
    io.write32(base + FALCON_BOOTVEC, bootvec)?;
    io.write32(base + FALCON_CPUCTL, FALCON_CPUCTL_STARTCPU)?;

    // Bounded wait for Falcon CPU to run and become idle (or report non-zero mailbox).
    for _ in 0..256 {
        let idle = io.read32(base + FALCON_IDLESTATE)?;
        let cpuctl = io.read32(base + FALCON_CPUCTL)?;
        if idle == 0 || (cpuctl & FALCON_CPUCTL_HALTED) != 0 {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Boots all ACR-authenticated video/security Falcons (`NVDEC0`, `NVENC0..2`, `SEC2`).
pub fn boot_video_engines(io: &mut impl RegisterIo) -> Result<VideoBootReport, NvStatus> {
    let mut report = VideoBootReport::empty();
    for engine in VideoEngine::ALL {
        if is_ls_authenticated(io, engine)? {
            report.ls_authenticated_mask |= engine.bit();
            report.started_mask |= engine.bit();
            if start_ls_falcon(io, engine, 0)? {
                report.ready_mask |= engine.bit();
            }
        }
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct MockVideoRegs {
        sctl_mask: u32,
        started: u32,
    }

    impl RegisterIo for MockVideoRegs {
        fn read32(&mut self, offset: u32) -> Result<u32, NvStatus> {
            for eng in VideoEngine::ALL {
                if offset == eng.base() + FALCON_SCTL {
                    return Ok(if (self.sctl_mask & eng.bit()) != 0 {
                        FALCON_SCTL_LSMODE
                    } else {
                        0
                    });
                }
                if offset == eng.base() + FALCON_IDLESTATE {
                    return Ok(0);
                }
                if offset == eng.base() + FALCON_DMACTL {
                    return Ok(1);
                }
            }
            Ok(0)
        }

        fn write32(&mut self, offset: u32, value: u32) -> Result<(), NvStatus> {
            for eng in VideoEngine::ALL {
                if offset == eng.base() + FALCON_CPUCTL && value == FALCON_CPUCTL_STARTCPU {
                    self.started |= eng.bit();
                }
            }
            Ok(())
        }
    }

    #[test]
    fn boots_only_acr_authenticated_video_falcons() {
        let mut regs = MockVideoRegs {
            sctl_mask: VideoEngine::Nvdec0.bit() | VideoEngine::Sec2.bit(),
            started: 0,
        };
        let report = boot_video_engines(&mut regs).unwrap();
        assert_eq!(
            report.ls_authenticated_mask,
            VideoEngine::Nvdec0.bit() | VideoEngine::Sec2.bit()
        );
        assert_eq!(report.ready_mask, report.ls_authenticated_mask);
        assert_eq!(regs.started, report.ls_authenticated_mask);
        assert_eq!(VideoEngine::Sec2.class_id(), 0xb6b9);
        assert_eq!(VideoEngine::Nvdec0.runlist_id(), 1);
    }
}
