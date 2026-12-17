// SPDX-FileCopyrightText: 2024 The Crossplane Authors <https://crossplane.io>
//
// SPDX-License-Identifier: Apache-2.0

package controller

import (
	ctrl "sigs.k8s.io/controller-runtime"

	"github.com/crossplane/upjet/v2/pkg/controller"
)

// The arsvivendi package runs the config, api, d1, dns, r2 and zero groups in
// one process. It chains the generated group setups, so it follows the groups
// across regeneration. Keep this list in step with ARSVIVENDI_GROUPS in
// scripts/build-family.sh and with the namespaced copy of this file.
var (
	arsvivendiSetups = []func(ctrl.Manager, controller.Options) error{
		Setup_config, Setup_api, Setup_d1, Setup_dns, Setup_r2, Setup_zero,
	}
	arsvivendiGatedSetups = []func(ctrl.Manager, controller.Options) error{
		SetupGated_config, SetupGated_api, SetupGated_d1, SetupGated_dns, SetupGated_r2, SetupGated_zero,
	}
	arsvivendiWebhookSetups = []func(ctrl.Manager) error{
		SetupWebhookWithManager_config, SetupWebhookWithManager_api, SetupWebhookWithManager_d1,
		SetupWebhookWithManager_dns, SetupWebhookWithManager_r2, SetupWebhookWithManager_zero,
	}
)

// Setup_arsvivendi creates the controllers of every arsvivendi group.
func Setup_arsvivendi(mgr ctrl.Manager, o controller.Options) error {
	for _, setup := range arsvivendiSetups {
		if err := setup(mgr, o); err != nil {
			return err
		}
	}
	return nil
}

// SetupGated_arsvivendi creates the controllers of every arsvivendi group
// behind the CRD gate.
func SetupGated_arsvivendi(mgr ctrl.Manager, o controller.Options) error {
	for _, setup := range arsvivendiGatedSetups {
		if err := setup(mgr, o); err != nil {
			return err
		}
	}
	return nil
}

// SetupWebhookWithManager_arsvivendi registers the conversion webhooks of every
// arsvivendi group.
func SetupWebhookWithManager_arsvivendi(mgr ctrl.Manager) error {
	for _, setup := range arsvivendiWebhookSetups {
		if err := setup(mgr); err != nil {
			return err
		}
	}
	return nil
}
