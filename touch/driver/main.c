// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Copyright (c) 2020-2023 Dorian Stoll
 *
 * Linux driver for Intel Precise Touch & Stylus
 *
 * Modified 2026-12-23 by Claude Opus 5.6 (Anthropic), an AI model, for use with the IOMMU
 * enabled. The changes are listed in our-changes.patch.
 * Modified 2026-12-25 by Claude Opus 5.6: include order only, no change to the code.
 */

#include <linux/completion.h>
#include <linux/delay.h>
#include <linux/device.h>
#include <linux/dma-mapping.h>
#include <linux/iommu-dma.h>
#include <linux/mei_cl_bus.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/slab.h>
#include <linux/stddef.h>
#include <linux/types.h>
#include <linux/workqueue.h>

#include "context.h"
#include "control.h"
#include "mei.h"
#include "receiver.h"
#include "spec-device.h"

/*
 * The MEI client ID for IPTS functionality.
 */
#define IPTS_ID UUID_LE(0x3e8d0870, 0x271a, 0x4208, 0x8e, 0xb5, 0x9a, 0xcb, 0x94, 0x02, 0xae, 0x04)

static void ipts_restart_work(struct work_struct *work)
{
	struct ipts_context *ipts = container_of(work, struct ipts_context, restart_work);

	WRITE_ONCE(ipts->restart_result, ipts_control_restart(ipts));
}

static int ipts_probe(struct mei_cl_device *cldev, const struct mei_cl_device_id *id)
{
	int ret = 0;
	struct ipts_context *ipts = NULL;

	if (!cldev)
		return -EFAULT;

	/*
	 * Only run while the IOMMU limits the touch controller to the buffers of this driver.
	 * Never fall back to unrestricted memory access.
	 */
	if (!use_dma_iommu(cldev->dev.parent)) {
		dev_err(&cldev->dev, "IOMMU protection is off for this device, refusing to start\n");
		return -EPERM;
	}

	ret = mei_cldev_enable(cldev);
	if (ret) {
		dev_err(&cldev->dev, "Failed to enable MEI device: %d\n", ret);
		return ret;
	}

	ipts = devm_kzalloc(&cldev->dev, sizeof(*ipts), GFP_KERNEL);
	if (!ipts) {
		mei_cldev_disable(cldev);
		return -ENOMEM;
	}

	ret = ipts_mei_init(&ipts->mei, cldev);
	if (ret) {
		dev_err(&cldev->dev, "Failed to init MEI bus logic: %d\n", ret);
		mei_cldev_disable(cldev);
		return ret;
	}

	ipts->dev = &cldev->dev;
	ipts->mode = IPTS_MODE_EVENT;

	mutex_init(&ipts->feature_lock);
	init_completion(&ipts->feature_event);
	INIT_WORK(&ipts->restart_work, ipts_restart_work);

	mei_cldev_set_drvdata(cldev, ipts);

	ret = ipts_control_start(ipts);
	if (ret) {
		dev_err(&cldev->dev, "Failed to start IPTS: %d\n", ret);
		disable_work_sync(&ipts->restart_work);
		ipts_control_stop(ipts);
		mei_cldev_disable(cldev);
		return ret;
	}

	return 0;
}

static void ipts_remove(struct mei_cl_device *cldev)
{
	int ret = 0;
	struct ipts_context *ipts = NULL;

	if (!cldev) {
		pr_err("MEI device is NULL!");
		return;
	}

	ipts = mei_cldev_get_drvdata(cldev);

	/* Wait for a running restart and prevent new ones, so that nothing starts the device again. */
	disable_work_sync(&ipts->restart_work);

	ret = ipts_control_stop(ipts);
	if (ret)
		dev_err(&cldev->dev, "Failed to stop IPTS: %d\n", ret);

	mei_cldev_disable(cldev);
}

static struct mei_cl_device_id ipts_device_id_table[] = {
	{ .uuid = IPTS_ID, .version = MEI_CL_VERSION_ANY },
	{},
};
MODULE_DEVICE_TABLE(mei, ipts_device_id_table);

static struct mei_cl_driver ipts_driver = {
	.id_table = ipts_device_id_table,
	.name = "ipts",
	.probe = ipts_probe,
	.remove = ipts_remove,
};
module_mei_cl_driver(ipts_driver);

MODULE_DESCRIPTION("IPTS touchscreen driver");
MODULE_AUTHOR("Dorian Stoll <dorian.stoll@tmsp.io>");
MODULE_LICENSE("GPL");
