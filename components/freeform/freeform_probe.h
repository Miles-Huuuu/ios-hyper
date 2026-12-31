/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_probe.h -- Phase 0 read-only Objective-C runtime introspection probe
 * for iOS 27 FrontBoard / SpringBoard / RunningBoard / KeyboardArbiter APIs.
 */
#pragma once

#import <Foundation/Foundation.h>

/*
 * Inspects iOS 27 SpringBoard private classes & selectors (read-only, zero mutation),
 * writes a human-readable report to HK_FREEFORM_PROBE_LOG, and returns the report text.
 */
NSString *hk_freeform_run_runtime_probe(void);
