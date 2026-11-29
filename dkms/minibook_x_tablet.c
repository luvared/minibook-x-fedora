// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Chuwi MiniBook X: firmware laptop/tablet mode.
 *
 * The firmware defines \_SB.ACMK.LTSM(mode) ("Laptop/Tablet Switch Mode"),
 * which the Windows accelerometer driver calls. With 1 (tablet) it sets the
 * EC register KBCD to 3, which disconnects the keyboard and switches its
 * backlight off; with 0 (laptop) it sets it back to 0. It also notifies
 * intel-hid (0xCC/0xCD).
 *
 * Nothing calls that method on Linux, so this module exposes it as
 * /sys/module/minibook_x_tablet/parameters/tablet_mode (0/1). The
 * minibook-tablet-mode service writes it according to the hinge angle.
 * Loading and unloading the module always leaves the machine in laptop mode
 * (keyboard enabled).
 */
#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/acpi.h>
#include <linux/dmi.h>
#include <linux/module.h>
#include <linux/mutex.h>

#define ACMK_PATH "\\_SB.ACMK"

static acpi_handle acmk;
static int tablet_mode;
static DEFINE_MUTEX(ltsm_lock);

static int ltsm_call(bool on)
{
	acpi_status status;

	status = acpi_execute_simple_method(acmk, "LTSM", on ? 1 : 0);
	if (ACPI_FAILURE(status)) {
		pr_err("LTSM(%d) failed: %s\n", on, acpi_format_exception(status));
		return -EIO;
	}
	return 0;
}

static int tablet_mode_set(const char *val, const struct kernel_param *kp)
{
	bool on;
	int ret;

	ret = kstrtobool(val, &on);
	if (ret)
		return ret;

	/* Before init (modprobe parameter): only store the value */
	if (!acmk) {
		tablet_mode = on;
		return 0;
	}

	mutex_lock(&ltsm_lock);
	ret = ltsm_call(on);
	if (!ret)
		tablet_mode = on;
	mutex_unlock(&ltsm_lock);
	return ret;
}

static const struct kernel_param_ops tablet_mode_ops = {
	.set = tablet_mode_set,
	.get = param_get_int,
};
module_param_cb(tablet_mode, &tablet_mode_ops, &tablet_mode, 0644);
MODULE_PARM_DESC(tablet_mode, "1 = tablet mode (keyboard and its backlight off), 0 = laptop mode");

static const struct dmi_system_id minibook_x_dmi[] = {
	{
		.matches = {
			DMI_MATCH(DMI_SYS_VENDOR, "CHUWI Innovation And Technology"),
			DMI_MATCH(DMI_PRODUCT_NAME, "MiniBook X"),
		},
	},
	{ }
};

static int __init minibook_x_tablet_init(void)
{
	acpi_handle h;

	if (!dmi_check_system(minibook_x_dmi))
		return -ENODEV;

	if (ACPI_FAILURE(acpi_get_handle(NULL, ACMK_PATH, &h)) ||
	    !acpi_has_method(h, "LTSM")) {
		pr_err("%s.LTSM not found\n", ACMK_PATH);
		return -ENODEV;
	}

	mutex_lock(&ltsm_lock);
	acmk = h;
	ltsm_call(tablet_mode);
	mutex_unlock(&ltsm_lock);
	pr_info("ready (%s mode)\n", tablet_mode ? "tablet" : "laptop");
	return 0;
}

static void __exit minibook_x_tablet_exit(void)
{
	mutex_lock(&ltsm_lock);
	if (tablet_mode)
		ltsm_call(false);
	acmk = NULL;
	mutex_unlock(&ltsm_lock);
}

module_init(minibook_x_tablet_init);
module_exit(minibook_x_tablet_exit);

MODULE_DESCRIPTION("Chuwi MiniBook X: call the ACPI LTSM method (tablet mode)");
MODULE_LICENSE("GPL");
MODULE_VERSION("1.1");
