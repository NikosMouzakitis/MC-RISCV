// boot.c -- first FreeRTOS test on MC-RISCV: tick, delay-until, preemption,
// yield (ecall) and a context switch on every path, then a checked summary.
//   task "per" (prio 3): periodic, every PERIOD_TICKS ticks, NPER times;
//                        checks that it is released exactly on time
//   task "bg"  (prio 1): background loop that yields (taskYIELD = ecall)
//   task "mid" (prio 2): woken by a notification from "per", counts
// Halts with 0 if everything matched, otherwise with a non-zero code.
#include "FreeRTOS.h"
#include "task.h"
#include "../mc.h"

#define PERIOD_TICKS 3
#define NPER 10
#define LOCAL __attribute__((section(".local.bss")))

static StackType_t st_per[512] LOCAL, st_bg[512] LOCAL, st_mid[512] LOCAL;
static StaticTask_t tcb_per LOCAL, tcb_bg LOCAL, tcb_mid LOCAL;
static TaskHandle_t h_mid;

volatile uint32_t bg_loops, mid_wakes;          // application data: shared memory
volatile uint32_t late;                         // releases not on their tick

static void per_task(void *p) {
    (void)p;
    TickType_t last = xTaskGetTickCount();
    for (int i = 0; i < NPER; i++) {
        xTaskDelayUntil(&last, PERIOD_TICKS);
        if (xTaskGetTickCount() != last) late++;
        puts_("per "); putu(i); puts_(" tick "); putu(last); puts_(" bg "); putu(bg_loops); puts_("\n");
        xTaskNotifyGive(h_mid);
    }
    vTaskDelay(2);                                // let mid run once more
    uint32_t ok = (late == 0) && (mid_wakes == NPER) && (bg_loops > 0);
    puts_(ok ? "FREERTOS OK" : "FREERTOS FAIL");
    puts_(" late "); putu(late); puts_(" mid "); putu(mid_wakes); puts_("\n");
    IO_HALT = ok ? 0 : 1;
    for (;;) ;
}

static void mid_task(void *p) {
    (void)p;
    for (;;) { ulTaskNotifyTake(pdTRUE, portMAX_DELAY); mid_wakes++; }
}

static void bg_task(void *p) {
    (void)p;
    for (;;) {
        for (volatile int k = 0; k < 50; k++) ;
        bg_loops++;
        taskYIELD();
    }
}

void rtos_init(void);

int main(void) {
    rtos_init();
    puts_("FreeRTOS " tskKERNEL_VERSION_NUMBER " on MC-RISCV\n");
    xTaskCreateStatic(per_task, "per", 512, NULL, 3, st_per, &tcb_per);
    h_mid = xTaskCreateStatic(mid_task, "mid", 512, NULL, 2, st_mid, &tcb_mid);
    xTaskCreateStatic(bg_task, "bg", 512, NULL, 1, st_bg, &tcb_bg);
    vTaskStartScheduler();
    puts_("scheduler returned\n");
    return 9;
}
