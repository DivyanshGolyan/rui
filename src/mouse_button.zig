const Mouse = @import("vaxis").Mouse;

pub fn releasesLeft(mouse: Mouse) bool {
    return mouse.type == .release and (mouse.button == .left or mouse.button == .none);
}
