//go:build ios && cgo

package libtsubasax

/*
#cgo CFLAGS: -x objective-c
#cgo LDFLAGS: -framework Foundation
#import <Foundation/Foundation.h>
#include <stdlib.h>
#include <string.h>

char* tsubasaxCopySystemTimeZoneName() {
    @autoreleasepool {
        NSTimeZone *timeZone = [NSTimeZone systemTimeZone];
        NSString *timeZoneName = [timeZone name];
        if (timeZoneName == nil) {
            return NULL;
        }
        const char *utf8 = [timeZoneName UTF8String];
        if (utf8 == NULL) {
            return NULL;
        }
        return strdup(utf8);
    }
}
*/
import "C"

import (
	"time"
	"unsafe"
)

func init() {
	raw := C.tsubasaxCopySystemTimeZoneName()
	if raw == nil {
		return
	}
	defer C.free(unsafe.Pointer(raw))

	tzName := C.GoString(raw)
	if tzName == "" {
		return
	}
	if loc, err := time.LoadLocation(tzName); err == nil {
		time.Local = loc
	}
}
