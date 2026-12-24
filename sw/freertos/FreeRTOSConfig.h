// FreeRTOSConfig.h -- FreeRTOS on the MC-RISCV HI core (single hart, M-mode).
// The CLINT (rtl/clint.v) is at the SiFive / QEMU-virt addresses; mtime counts
// clock cycles, so configCPU_CLOCK_HZ / configTICK_RATE_HZ is the tick period
// in cycles (RTOS_TICK, default 10000 cycles, as the light tick of the bare-metal interrupt runs).
#ifndef FREERTOS_CONFIG_H
#define FREERTOS_CONFIG_H

#ifndef RTOS_TICK
#define RTOS_TICK 10000
#endif

#define configMTIME_BASE_ADDRESS                0x0200BFF8UL
#define configMTIMECMP_BASE_ADDRESS             0x02004000UL
#define configCPU_CLOCK_HZ                      ( 100000000UL )
#define configTICK_RATE_HZ                      ( configCPU_CLOCK_HZ / RTOS_TICK )

#define configUSE_PREEMPTION                    1
#define configUSE_TIME_SLICING                  1
#define configUSE_PORT_OPTIMISED_TASK_SELECTION 0
#define configMAX_PRIORITIES                    5
#define configMINIMAL_STACK_SIZE                256          // words
#define configMAX_TASK_NAME_LEN                 8
#define configTICK_TYPE_WIDTH_IN_BITS           TICK_TYPE_WIDTH_32_BITS
#define configIDLE_SHOULD_YIELD                 1
#define configUSE_TASK_NOTIFICATIONS            1
#define configUSE_MUTEXES                       1
#define configUSE_COUNTING_SEMAPHORES           1
#define configQUEUE_REGISTRY_SIZE               0
#define configUSE_TIMERS                        0
#define configUSE_IDLE_HOOK                     0
#define configUSE_TICK_HOOK                     0
#define configUSE_MALLOC_FAILED_HOOK            0
#define configCHECK_FOR_STACK_OVERFLOW          0
#define configGENERATE_RUN_TIME_STATS           0
#define configUSE_TRACE_FACILITY                0
#define configUSE_CO_ROUTINES                   0

// static allocation only: every TCB and stack is a named object the linker
// script can place (in the core's local RAM, see link.ld)
#define configSUPPORT_STATIC_ALLOCATION         1
#define configSUPPORT_DYNAMIC_ALLOCATION        0
#define configKERNEL_PROVIDED_STATIC_MEMORY     1

#define INCLUDE_vTaskDelay                      1
#define INCLUDE_xTaskDelayUntil                 1
#define INCLUDE_vTaskSuspend                    1
#define INCLUDE_xTaskGetSchedulerState          1
#define INCLUDE_xTaskGetCurrentTaskHandle       1

void rtos_assert_failed(const char *file, int line);
#define configASSERT( x ) do { if( !( x ) ) rtos_assert_failed( __FILE__, __LINE__ ); } while( 0 )

#endif
