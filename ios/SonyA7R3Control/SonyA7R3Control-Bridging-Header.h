#ifndef SonyA7R3Control_Bridging_Header_h
#define SonyA7R3Control_Bridging_Header_h

// Liaison statique requise pour libndi_ios.a sur iOS
#define PROCESSINGNDILIB_STATIC 1

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#import "Processing.NDI.Lib.h"
#pragma clang diagnostic pop

#endif /* SonyA7R3Control_Bridging_Header_h */
