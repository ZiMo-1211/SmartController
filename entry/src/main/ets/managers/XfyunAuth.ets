// entry/src/main/ets/managers/XfyunAuth.ets
//
// 【已废弃】讯飞语音鉴权工具
//
// 语音识别已改为连接设备本地 AI 服务（SenseVoice，ws://<设备IP>:8007），
// 本地服务无需鉴权，因此本类不再被任何代码调用。
// AsrWebSocketManager 已改为直接用 API_URL + 端口 8007 连接本地服务。
//
// 保留此文件仅为兼容历史引用；其中的讯飞鉴权逻辑已全部移除。
// 若确认无外部引用，可直接删除本文件，并从 entry/oh-package.json5
// 中移除 "@ohos/crypto-js" 依赖。

export class XfyunAuth {
  /**
   * 已废弃：本地 ASR 无需鉴权。
   * @deprecated 请使用 AsrWebSocketManager 直接连接本地服务
   */
  static generateAuthUrl(): string {
    console.warn('[XfyunAuth] 讯飞鉴权已废弃，语音识别现使用设备本地 AI 服务');
    return '';
  }
}
