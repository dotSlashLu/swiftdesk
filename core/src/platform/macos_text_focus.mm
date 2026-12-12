#include <ApplicationServices/ApplicationServices.h>
#include <algorithm>
#include <cmath>
#include <memory>

struct FocusRect {
    int32_t x, y, width, height;
};

struct FocusGeometry {
    FocusRect field, caret;
    bool hasCaret, secure;
};

namespace {

using Attribute = std::unique_ptr<const void, decltype(&CFRelease)>;

Attribute read(AXUIElementRef element, CFStringRef name) {
    CFTypeRef value = nullptr;
    AXUIElementCopyAttributeValue(element, name, &value);
    return Attribute(value, CFRelease);
}

bool isEditable(AXUIElementRef element, CFTypeRef role, bool secure) {
    if (secure) return true;
    if (!role || !(CFEqual(role, kAXTextFieldRole) || CFEqual(role, kAXTextAreaRole) ||
                   CFEqual(role, kAXComboBoxRole))) return false;
    Boolean settable = false;
    if (AXUIElementIsAttributeSettable(element, kAXValueAttribute, &settable) == kAXErrorSuccess && settable) {
        return true;
    }
    auto editable = read(element, CFSTR("AXEditable"));
    return editable && CFEqual(editable.get(), kCFBooleanTrue);
}

bool rectOnDisplay(CGRect rect, CGRect display, int32_t width, int32_t height, FocusRect *out) {
    if (CGRectIsNull(rect) || CGRectIsInfinite(rect) || !std::isfinite(CGRectGetMinX(rect)) ||
        !std::isfinite(CGRectGetMinY(rect)) || !std::isfinite(CGRectGetMaxX(rect)) ||
        !std::isfinite(CGRectGetMaxY(rect))) return false;
    CGRect visible = CGRectIntersection(rect, display);
    if (CGRectIsNull(visible) || CGRectIsEmpty(visible)) return false;
    double sx = width / display.size.width;
    double sy = height / display.size.height;
    int32_t x = std::floor((CGRectGetMinX(visible) - CGRectGetMinX(display)) * sx);
    int32_t y = std::floor((CGRectGetMinY(visible) - CGRectGetMinY(display)) * sy);
    int32_t maxX = std::min<double>(width, std::ceil((CGRectGetMaxX(visible) - CGRectGetMinX(display)) * sx));
    int32_t maxY = std::min<double>(height, std::ceil((CGRectGetMaxY(visible) - CGRectGetMinY(display)) * sy));
    *out = {x, y, maxX - x, maxY - y};
    return out->width > 0 && out->height > 0;
}

} // namespace

extern "C" bool SwiftDeskTextFocusGeometry(uint32_t displayID, int32_t width, int32_t height, FocusGeometry *out) {
    if (width < 1 || height < 1 || !AXIsProcessTrusted()) return false;
    CGRect display = CGDisplayBounds(displayID);
    if (CGRectIsEmpty(display)) return false;
    auto system = Attribute(AXUIElementCreateSystemWide(), CFRelease);
    auto systemElement = (AXUIElementRef)system.get();
    if (!systemElement) return false;
    auto focus = read(systemElement, kAXFocusedUIElementAttribute);
    if (!focus || CFGetTypeID(focus.get()) != AXUIElementGetTypeID()) return false;
    auto element = (AXUIElementRef)focus.get();
    AXUIElementSetMessagingTimeout(element, 0.09);
    auto role = read(element, kAXRoleAttribute);
    auto subrole = read(element, kAXSubroleAttribute);
    bool secure = subrole && CFEqual(subrole.get(), kAXSecureTextFieldSubrole);
    if (!isEditable(element, role.get(), secure)) return false;

    auto position = read(element, kAXPositionAttribute);
    auto size = read(element, kAXSizeAttribute);
    CGPoint origin;
    CGSize extent;
    if (!position || !size || CFGetTypeID(position.get()) != AXValueGetTypeID() ||
        CFGetTypeID(size.get()) != AXValueGetTypeID() ||
        !AXValueGetValue((AXValueRef)position.get(), kAXValueTypeCGPoint, &origin) ||
        !AXValueGetValue((AXValueRef)size.get(), kAXValueTypeCGSize, &extent)) return false;
    const CGRect field = { origin, extent };
    if (!rectOnDisplay(field, display, width, height, &out->field)) return false;
    out->secure = secure;
    out->hasCaret = false;
    if (secure) return true;

    auto range = read(element, kAXSelectedTextRangeAttribute);
    CFRange selection;
    if (!range || CFGetTypeID(range.get()) != AXValueGetTypeID() ||
        !AXValueGetValue((AXValueRef)range.get(), kAXValueTypeCFRange, &selection) ||
        selection.location < 0 || selection.length != 0) return true;
    CFTypeRef rawCaret = nullptr;
    AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute,
                                                range.get(), &rawCaret);
    auto caret = Attribute(rawCaret, CFRelease);
    CGRect caretBounds;
    if (caret && CFGetTypeID(caret.get()) == AXValueGetTypeID() &&
        AXValueGetValue((AXValueRef)caret.get(), kAXValueTypeCGRect, &caretBounds) &&
        CGRectContainsPoint(CGRectInset(field, -2, -2), caretBounds.origin)) {
        caretBounds.size.width = std::max<CGFloat>(1, caretBounds.size.width);
        out->hasCaret = rectOnDisplay(caretBounds, display, width, height, &out->caret);
    }
    return true;
}
