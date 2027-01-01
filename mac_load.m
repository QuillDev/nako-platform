// Processor time, free memory, power source and graphics use.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#include <mach/mach.h>
#include <sys/sysctl.h>

static uint64_t graphics_percent_plus_one(void) {
    io_service_t card = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
    if (!card) return 0;
    NSDictionary *stats = CFBridgingRelease(IORegistryEntryCreateCFProperty(card, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0));
    IOObjectRelease(card);
    if (![stats isKindOfClass:NSDictionary.class]) return 0;
    NSNumber *used = stats[@"Device Utilization %"];
    return [used isKindOfClass:NSNumber.class] ? MIN(used.unsignedLongLongValue, 100) + 1 : 0;
}

int32_t platform_system_load(uint64_t *out) {
    @autoreleasepool {
        host_cpu_load_info_data_t cpu;
        mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
        mach_port_t host = mach_host_self();
        kern_return_t got = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count);
        mach_port_deallocate(mach_task_self(), host);
        if (got != KERN_SUCCESS) return 1;
        int level = 0;
        uint64_t memory = 0;
        size_t level_size = sizeof level, memory_size = sizeof memory;
        if (sysctlbyname("kern.memorystatus_level", &level, &level_size, NULL, 0) || sysctlbyname("hw.memsize", &memory, &memory_size, NULL, 0) || level < 0) return 2;
        CFTypeRef power = IOPSCopyPowerSourcesInfo();
        CFStringRef source = power ? IOPSGetProvidingPowerSourceType(power) : NULL;
        out[0] = cpu.cpu_ticks[CPU_STATE_IDLE];
        out[1] = (uint64_t)cpu.cpu_ticks[CPU_STATE_IDLE] + cpu.cpu_ticks[CPU_STATE_USER] + cpu.cpu_ticks[CPU_STATE_SYSTEM] + cpu.cpu_ticks[CPU_STATE_NICE];
        out[2] = memory / 100 * (uint64_t)level;
        out[3] = source && CFEqual(source, CFSTR(kIOPMBatteryPowerKey));
        out[4] = graphics_percent_plus_one();
        if (power) CFRelease(power);
        return 0;
    }
}
