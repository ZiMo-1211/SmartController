// entry/src/main/ets/components/chat/VoiceInputButton.ets
import { PermissionManager } from '../../managers/PermissionManager';
import { AudioCaptureManager } from '../../managers/AudioCaptureManager';
import { AsrWebSocketManager } from '../../managers/AsrWebSocketManager';
import { network_connect } from "ets/network/network_connect";
import common from '@ohos.app.ability.common';

// 同一个按钮支持两种说话方式：
// 1) 按住说话：按下即开始录音，按住时长 >= TAP_MAX_MS，松开结束并识别；
// 2) 点击说话：短按一下（< TAP_MAX_MS）开始持续录音，说完后再点一下结束并识别。
const TAP_MAX_MS: number = 300;

@ComponentV2
export struct VoiceInputButton {
  @Local recognizedText: string = '';
  @Local isRecording: boolean = false;
  @Local statusText: string = '按住说话';
  @Local permissionGranted: boolean = false;
  @Local tapMode: boolean = false; // true = 处于"点击说话"的持续录音状态
  private context = getContext(this) as common.UIAbilityContext;
  private audioManager: AudioCaptureManager = new AudioCaptureManager();
  private asrManager: AsrWebSocketManager = new AsrWebSocketManager();
  private timerId: number = -1;
  // 连接中 / 用户已松手但连接未就绪：用于处理"点一下"过快的情况
  private connecting: boolean = false;
  private pendingStop: boolean = false;
  // 本次按下的时间、以及是否由本次按下启动了新录音（用来区分"第一次点击"和"第二次点击"）
  private downAt: number = 0;
  private downStarted: boolean = false;

  async aboutToAppear(): Promise<void> {
    this.permissionGranted = await PermissionManager.checkAndRequestPermissions(this.context);
    if (!this.permissionGranted) { this.statusText = '缺少必要权限'; return; }
    await this.audioManager.init();
    this.setupAsrCallbacks();
  }

  aboutToDisappear(): void {
    if (this.timerId !== -1) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
    this.connecting = false;
    this.pendingStop = false;
    this.tapMode = false;
    this.downStarted = false;
    this.audioManager.release();
    this.asrManager.disconnect();
  }

  setupAsrCallbacks(): void {
    this.asrManager.setCallbacks({
      onOpen: () => {
        // 点击说话模式下，连接就绪后提示可以点击结束；长按模式沿用原提示
        this.statusText = this.tapMode ? '正在聆听，点击按钮结束' : '连接成功，请说话...';
        this.isRecording = true;
      },
      onResult: (text: string, isFinal: boolean) => {
        this.recognizedText = text;
        this.connecting = false;
        this.pendingStop = false;
        this.tapMode = false;
        this.isRecording = false;
        this.audioManager.stop();
        if (isFinal && text.length > 0) {
          // 发送设备控制指令（允许失败）
          try {
            network_connect.send(text).catch((e: Error) => console.warn('发送设备指令失败:', e.message));
          } catch (e) { /* 忽略异常 */ }
          this.statusText = '识别完成';
        } else {
          // 语音太短或没听清：也要复位状态，避免界面一直停在"正在结束识别"
          this.statusText = '未识别到语音';
        }
        setTimeout(() => {
          this.recognizedText = '';
        }, 2000);
      },
      onError: (error: Error) => {
        this.statusText = `识别出错: ${error.message}`;
        this.isRecording = false;
        this.connecting = false;
        this.pendingStop = false;
        this.tapMode = false;
        this.audioManager.stop();
      },
      onClose: () => {
        this.statusText = '连接已关闭';
        this.isRecording = false;
        this.connecting = false;
        this.pendingStop = false;
        this.tapMode = false;
      }
    });
  }

  async startRecording(): Promise<void> {
    if (this.isRecording || this.connecting) return;
    this.connecting = true;
    this.pendingStop = false;
    try {
      this.recognizedText = '';
      this.statusText = '正在连接...';
      this.timerId = setTimeout(() => {
        this.statusText = '连接超时，请重试';
        this.isRecording = false;
        this.connecting = false;
        this.pendingStop = false;
        this.tapMode = false;
        this.asrManager.disconnect();
      }, 7000);
      await this.asrManager.connect();
      clearTimeout(this.timerId);
      this.timerId = -1;
      this.connecting = false;
      this.audioManager.start((audioData: ArrayBuffer) => {
        this.asrManager.sendAudio(audioData);
      });
      // 用户在连接就绪前就松手了：立即补交结束帧，避免连接悬挂
      if (this.pendingStop) {
        this.pendingStop = false;
        this.asrManager.sendEnd();
        this.audioManager.stop();
        this.statusText = '正在结束识别...';
      }
    } catch (err) {
      clearTimeout(this.timerId);
      this.timerId = -1;
      this.connecting = false;
      this.pendingStop = false;
      this.tapMode = false;
      this.statusText = `连接失败: ${JSON.stringify(err)}`;
    }
  }

  stopRecording(): void {
    if (!this.isRecording) {
      // 点得太快、连接尚未就绪：记下用户意图，就绪后立即结束
      if (this.connecting) this.pendingStop = true;
      return;
    }
    this.asrManager.sendEnd();
    this.audioManager.stop();
    this.isRecording = false;
    this.statusText = '正在结束识别...';
  }

  // 手指按下：处于"点击说话"中则等松手关闭；否则启动一次新录音
  onPressDown(): void {
    this.downAt = Date.now();
    this.downStarted = false;
    if (this.tapMode) {
      // 第二次点击：不重新开始，松手时结束（见 onPressUp）
      return;
    }
    if (this.isRecording || this.connecting) return;
    if (!this.permissionGranted) {
      PermissionManager.checkAndRequestPermissions(this.context).then((granted: boolean) => {
        this.permissionGranted = granted;
        if (granted) {
          this.downStarted = true;
          this.startRecording();
        }
      });
    } else {
      this.downStarted = true;
      this.startRecording();
    }
  }

  // 手指抬起 / 触摸取消：按按压时长和当前状态区分"点击"与"长按松手"
  onPressUp(canceled: boolean): void {
    const held: number = Date.now() - this.downAt;
    if (this.tapMode) {
      // 点击说话中再点一次：结束并提交识别
      this.tapMode = false;
      this.stopRecording();
      return;
    }
    if (!this.downStarted) return;
    if (!canceled && held < TAP_MAX_MS && (this.isRecording || this.connecting)) {
      // 短按：不结束，转为"点击说话"的持续录音，等下一次点击关闭
      this.tapMode = true;
      if (this.isRecording) {
        this.statusText = '正在聆听，点击按钮结束';
      }
      return;
    }
    // 长按松手（原"按住说话"）或触摸被取消：结束并提交
    this.stopRecording();
  }

  build() {
    Column() {
      if (this.recognizedText) {
        Text(this.recognizedText)
          .fontSize(14).fontColor('#000000').maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding(8).backgroundColor('#F0F9FF').borderRadius(8)
          .constraintSize({ maxWidth: '90%' }).margin({ bottom: 8 })
      }
      Text(this.statusText)
        .fontSize(12).fontColor((this.isRecording || this.tapMode) ? '#FFD700' : '#8899AA')
        .margin({ bottom: 6 })
      Button() {
        if (this.tapMode) {
          Text('点击结束说话').fontSize(14).fontColor('#FFFFFF').textAlign(TextAlign.Center).width('100%')
        } else if (this.isRecording) {
          Text('松开结束').fontSize(14).fontColor('#FFFFFF').textAlign(TextAlign.Center).width('100%')
        } else {
          Text('按住说话').fontSize(14).fontColor('#FFFFFF').textAlign(TextAlign.Center).width('100%')
        }
      }
      .width(180).height(44).borderRadius(22)
      .backgroundColor((this.isRecording || this.tapMode) ? '#FF4D4F' : '#4A90E2')
      .shadow({ radius: 6, color: (this.isRecording || this.tapMode) ? '#FF4D4F40' : '#4A90E240', offsetY: 3 })
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down) {
          this.onPressDown();
        } else if (event.type === TouchType.Up) {
          this.onPressUp(false);
        } else if (event.type === TouchType.Cancel) {
          this.onPressUp(true);
        }
      })
    }
    .width('100%').padding({ top: 8, bottom: 12 }).alignItems(HorizontalAlign.Center)
  }
}
