/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0100;
const TAG: string = 'PermissionHelper';

export const MIC_PERMISSION: Permissions = 'ohos.permission.MICROPHONE';

function isMicGranted(atManager: abilityAccessCtrl.AtManager): boolean {
  try {
    const bundleInfo = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const tokenId: number = bundleInfo.appInfo.accessTokenId;
    const status: abilityAccessCtrl.GrantStatus = atManager.checkAccessTokenSync(tokenId, MIC_PERMISSION);
    return status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
  } catch (e) {
    const err = e as BusinessError;
    hilog.warn(DOMAIN, TAG, 'check token failed, code=%{public}d, msg=%{public}s', err.code, err.message);
    return false;
  }
}

/**
 * 已授权直接返回 true；未授权时发起一次运行时授权申请。
 * 用户此前拒绝过的情况下系统不再弹窗，直接返回 false，界面停留在权限提示。
 */
export async function ensureMicPermission(context: common.UIAbilityContext): Promise<boolean> {
  const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  if (isMicGranted(atManager)) {
    return true;
  }
  try {
    const permissions: Permissions[] = [MIC_PERMISSION];
    const result = await atManager.requestPermissionsFromUser(context, permissions);
    if (result.authResults.length > 0 && result.authResults[0] === 0) {
      return true;
    }
    return false;
  } catch (e) {
    const err = e as BusinessError;
    hilog.error(DOMAIN, TAG, 'request permission failed, code=%{public}d, msg=%{public}s', err.code, err.message);
    return false;
  }
}