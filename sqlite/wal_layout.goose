// Storage geometry is independent of the number of live mapped regions.
namespace sqlite;

const FRAME_SIZE: i64 = 4120;
const REGION_BYTES: i64 = 32768;
const REGION_FRAMES: i64 = 4096;
const DIRECTORY_START: i64 = 136;
const FIRST_REGION_FRAMES: i64 = REGION_FRAMES-DIRECTORY_START/4;
const REGION_WAL_LIMIT: i64 = 32 + FRAME_SIZE * FIRST_REGION_FRAMES;

// Absolute frame numbers start at one. Only region zero reserves bytes
// for the duplicated header, locks and checkpoint state. Hash values
// restart at one in every region.
struct FrameAddress {
    region: i64,
    local_frame: i64,
    page_offset: i64,
}

fn frame_address(frame: i64) -> FrameAddress {
    let ordinal = frame-1+DIRECTORY_START/4;
    let region = ordinal/REGION_FRAMES;
    let local_frame = if region == 0 { frame } else { ordinal%REGION_FRAMES+1 };
    return FrameAddress { region: region, local_frame: local_frame, page_offset: (ordinal%REGION_FRAMES)*4 };
}
