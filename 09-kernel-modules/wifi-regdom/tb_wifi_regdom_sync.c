// SPDX-License-Identifier: GPL-2.0-only
/*
 * tb_wifi_regdom_sync.c (v2) - Persistent WCN7850 (ath12k) CN regulatory guard
 *
 * TB710FU's stock ath12k.ko has custom stability fixes (tb_poll_off, tb_rx_ampdu,
 * tb_hw_dedup) compiled without CONFIG_ATH_REG_DYNAMIC_USER_REG_HINTS.
 * Moreover, ath12k_mac_op_add_interface() (when ap0 is brought up) and
 * ath12k_mac_op_sta_state() (when STA completes auth) re-apply cached boot-time
 * world reg_info ("00"), overwriting phy#0 back to country 00 (all 5 GHz channels
 * NO_IR, 20 dBm cap) and breaking concurrent 5 GHz AP startup.
 *
 * v2 fixes this cleanly at the cfg80211 layer without replacing stock ath12k.ko:
 *  1. Synchronously applies CN + 6 GHz 320 MHz regdomain on init.
 *  2. Wraps wiphy->reg_notifier: whenever ath12k emits a driver-initiated "00"
 *     world-regd overwrite, suppresses pushing passive "00" channels to FW and
 *     immediately re-queues CN via regulatory_set_wiphy_regd() (rate-limited).
 *  3. Restores wiphy->reg_notifier cleanly under rtnl_lock + wiphy_lock on exit.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/jiffies.h>
#include <linux/netdevice.h>
#include <linux/rtnetlink.h>
#include <net/cfg80211.h>

static char *ifname = "wlp1s0";
module_param(ifname, charp, 0444);
MODULE_PARM_DESC(ifname, "Wireless interface name (default: wlp1s0)");

/*
 * Non-overlapping sorted regulatory rules matching China (CN) 2.4/5 GHz +
 * WCN7850 6 GHz 320 MHz indoor capability.
 */
static const struct {
	u32 start_khz;
	u32 end_khz;
	u32 max_bw_khz;
	u32 max_eirp_mbm;
	u32 flags;
} tb_cn_rules[] = {
	/* 2.4 GHz: 2400-2483 MHz @ 40 MHz, 20 dBm */
	{ 2400000, 2483000,  40000, 2000, 0 },
	/* 5 GHz UNII-1 (ch 36-48): active (NO_IR cleared!), 23 dBm */
	{ 5150000, 5250000,  80000, 2300, NL80211_RRF_NO_OUTDOOR | NL80211_RRF_AUTO_BW },
	/* 5 GHz UNII-2A (ch 52-64): DFS, AUTO_BW enables 160 MHz with UNII-1 */
	{ 5250000, 5350000,  80000, 2000, NL80211_RRF_DFS | NL80211_RRF_NO_OUTDOOR | NL80211_RRF_AUTO_BW },
	/* 5 GHz UNII-2C (ch 100-144): DFS 160 MHz */
	{ 5490000, 5725000, 160000, 2000, NL80211_RRF_DFS | NL80211_RRF_AUTO_BW },
	/* 5 GHz UNII-3 (ch 149-165): active non-DFS (AP/Miracast GO!), 30 dBm (CN max 33 dBm) */
	{ 5725000, 5850000,  80000, 3000, NL80211_RRF_AUTO_BW },
	/* 6 GHz (Wi-Fi 7 320 MHz indoor preserved) */
	{ 5925000, 7125000, 320000, 2400, NL80211_RRF_NO_OUTDOOR | NL80211_RRF_AUTO_BW },
};

static struct wiphy *tb_wiphy;
static void (*tb_orig_notifier)(struct wiphy *wiphy,
				struct regulatory_request *request);
static struct ieee80211_regdomain *tb_cn_rd;
static unsigned long tb_rl_window;
static unsigned int tb_rl_count;

static void tb_reg_notifier(struct wiphy *wiphy,
			    struct regulatory_request *request)
{
	if (request &&
	    wiphy == tb_wiphy &&
	    tb_cn_rd &&
	    request->initiator == NL80211_REGDOM_SET_BY_DRIVER &&
	    request->alpha2[0] == '0' && request->alpha2[1] == '0') {
		unsigned long now = jiffies;

		if (time_after(now, tb_rl_window + HZ)) {
			tb_rl_window = now;
			tb_rl_count = 0;
		}
		if (++tb_rl_count <= 8) {
			pr_info_ratelimited("tb_wifi_regdom_sync: intercepted driver world-regd (00), re-applying CN\n");
			regulatory_set_wiphy_regd(wiphy, tb_cn_rd);
			return;
		}
		pr_warn_ratelimited("tb_wifi_regdom_sync: world-regd intercept rate limit hit\n");
	}

	if (tb_orig_notifier)
		tb_orig_notifier(wiphy, request);
}

static int __init tb_wifi_regdom_sync_init(void)
{
	struct net_device *ndev;
	struct wireless_dev *wdev;
	struct wiphy *wiphy;
	size_t n = ARRAY_SIZE(tb_cn_rules);
	size_t i;
	int ret;

	tb_cn_rd = kzalloc(struct_size(tb_cn_rd, reg_rules, n), GFP_KERNEL);
	if (!tb_cn_rd)
		return -ENOMEM;

	tb_cn_rd->n_reg_rules = n;
	tb_cn_rd->alpha2[0] = 'C';
	tb_cn_rd->alpha2[1] = 'N';
	tb_cn_rd->dfs_region = NL80211_DFS_FCC;

	for (i = 0; i < n; i++) {
		tb_cn_rd->reg_rules[i].freq_range.start_freq_khz = tb_cn_rules[i].start_khz;
		tb_cn_rd->reg_rules[i].freq_range.end_freq_khz = tb_cn_rules[i].end_khz;
		tb_cn_rd->reg_rules[i].freq_range.max_bandwidth_khz = tb_cn_rules[i].max_bw_khz;
		tb_cn_rd->reg_rules[i].power_rule.max_antenna_gain = 0;
		tb_cn_rd->reg_rules[i].power_rule.max_eirp = tb_cn_rules[i].max_eirp_mbm;
		tb_cn_rd->reg_rules[i].flags = tb_cn_rules[i].flags;
	}

	rtnl_lock();
	ndev = __dev_get_by_name(&init_net, ifname);
	if (!ndev) {
		rtnl_unlock();
		kfree(tb_cn_rd);
		tb_cn_rd = NULL;
		pr_err("tb_wifi_regdom_sync: interface %s not found\n", ifname);
		return -ENODEV;
	}

	wdev = ndev->ieee80211_ptr;
	if (!wdev || !wdev->wiphy) {
		rtnl_unlock();
		kfree(tb_cn_rd);
		tb_cn_rd = NULL;
		pr_err("tb_wifi_regdom_sync: %s has no wiphy\n", ifname);
		return -EINVAL;
	}
	wiphy = wdev->wiphy;

	if (!(wiphy->regulatory_flags & REGULATORY_WIPHY_SELF_MANAGED)) {
		rtnl_unlock();
		kfree(tb_cn_rd);
		tb_cn_rd = NULL;
		pr_info("tb_wifi_regdom_sync: %s is not self-managed, skipping\n", ifname);
		return 0;
	}

	wiphy_lock(wiphy);
	tb_orig_notifier = wiphy->reg_notifier;
	tb_wiphy = wiphy;
	tb_rl_window = jiffies;
	tb_rl_count = 0;
	wiphy->reg_notifier = tb_reg_notifier;

	ret = regulatory_set_wiphy_regd_sync(wiphy, tb_cn_rd);
	if (ret) {
		wiphy->reg_notifier = tb_orig_notifier;
		tb_wiphy = NULL;
		tb_orig_notifier = NULL;
	}
	wiphy_unlock(wiphy);
	rtnl_unlock();

	if (ret) {
		kfree(tb_cn_rd);
		tb_cn_rd = NULL;
		pr_err("tb_wifi_regdom_sync: regulatory_set_wiphy_regd_sync failed (%d)\n", ret);
		return ret;
	}

	pr_info("tb_wifi_regdom_sync: applied persistent CN + 6GHz regdomain guard to %s\n", ifname);
	return 0;
}

static void __exit tb_wifi_regdom_sync_exit(void)
{
	struct net_device *ndev;

	rtnl_lock();
	ndev = __dev_get_by_name(&init_net, ifname);
	if (ndev && ndev->ieee80211_ptr &&
	    ndev->ieee80211_ptr->wiphy == tb_wiphy && tb_wiphy) {
		wiphy_lock(tb_wiphy);
		if (tb_wiphy->reg_notifier == tb_reg_notifier)
			tb_wiphy->reg_notifier = tb_orig_notifier;
		wiphy_unlock(tb_wiphy);
	}
	tb_wiphy = NULL;
	tb_orig_notifier = NULL;
	rtnl_unlock();

	kfree(tb_cn_rd);
	tb_cn_rd = NULL;
	pr_info("tb_wifi_regdom_sync: removed persistent CN regdomain guard\n");
}

module_init(tb_wifi_regdom_sync_init);
module_exit(tb_wifi_regdom_sync_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("TB710FU Wave2+Wave4 Optimization");
MODULE_DESCRIPTION("Persistent CN regulatory domain guard for self-managed WCN7850 ath12k wiphy");
