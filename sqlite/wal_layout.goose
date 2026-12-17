// Storage geometry is independent of the number of live mapped regions.
namespace sqlite;

const FRAME_SIZE: i64 = 4120;
const REGION_BYTES: i64 = 32768;
const REGION_FRAMES: i64 = 4096;
const DIRECTORY_START: i64 = 136;
const FIRST_REGION_FRAMES: i64 = REGION_FRAMES-DIRECTORY_START/4;
// Admission policy, independent of layout arithmetic and the frame codec.
const LIVE_INDEX_LIMIT: i64 = 3 * REGION_BYTES;
const LIVE_FRAMES: i64 = FIRST_REGION_FRAMES + 2 * REGION_FRAMES;
const LIVE_WAL_LIMIT: i64 = 32 + FRAME_SIZE * LIVE_FRAMES;

fn index_bytes(frames: i64) -> i64 {
    if frames == 0 { return REGION_BYTES; }
    return (frame_address(frames).region+1)*REGION_BYTES;
}

fn directory_offset(frame: i64) -> i64 {
    let addr = frame_address(frame);
    return addr.region*REGION_BYTES + addr.page_offset;
}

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
