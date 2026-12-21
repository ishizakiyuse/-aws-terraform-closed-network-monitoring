Terraformによる完全閉域網バッチ基盤の構築と障害自動検知・切り分け実践


# Terraformによる完全閉域網バッチ基盤の構築と障害自動検知・切り分け実践

## 1. 要件定義（前提条件）
夜間バッチ処理を行う社内基幹サブシステム（外部公開不要）を想定し、以下の4つの要件を設定して設計・構築を行いました。

* **可用性・検知要件：** バッチ処理の異常（`ERROR`ログ）発生時、人間がサーバーへログインせずとも **3分以内（MTTD 3分以内）** に運用担当者へメール通知が届くこと。
* **セキュリティ要件：** インターネットからのインバウンド・アウトバウンド通信を完全遮断し、DB認証情報をコードや環境変数に平文で持たないこと。
* **再現性要件：** 手作業を排除し、Terraform により単一コマンドで環境の構築（`apply`）および破棄（`destroy`）が再現できること。
* **コスト要件（検証環境枠）：** 個人検証のため、1時間あたりの稼働コストを **約15円以内** に抑え、検証完了後は即座にリソースを破棄して月額コストを数十円以下にすること。

## 2. 設計判断とトレードオフ（採用理由と捨てた選択肢）

| 設計項目 | 採用した構成 | 捨てた選択肢・トレードオフの判断理由 |
| :--- | :--- | :--- |
| **閉域網からのAWS API通信経路** | **VPCエンドポイント（Interface型 × 5）** | **NAT Gateway を不採用。** NAT Gatewayはインターネット経由の経路が開くためセキュリティリスクが残り、時間単価も高い（約$0.062/時＋通信料）。AWS内部の閉域ネットワークのみで完結するVPCエンドポイントを優先した。 |
| **アベイラビリティゾーン（AZ）構成** | **シングルAZ（ap-northeast-1aのみ）** | **マルチAZを不採用（コスト優先）。** Interface型VPCエンドポイントは「1AZ × 1サービス」ごとに約$0.014/時が課金される。今回5サービスを利用するため、検証環境では1AZに絞りコストを50%削減した。**※本番環境で可用性99.9%以上を求める場合は2AZ（1a/1c）構成へ拡張する設計とする。** |
| **秘密情報の管理方式** | **AWS Secrets Manager** | **コード内ハードコーディング・平文環境変数を不採用。** IAMロールとVPCエンドポイント経由で実行時に動的取得する設計とし、漏洩リスクを排除した。 |
| **ログ監視・通知方式** | **CloudWatch Logs メトリクスフィルター ＋ Alarm ＋ SNS** | **EC2内での独自監視スクリプト構築を不採用。** サーバー側のプロセス停止に引きずられないよう、マネージドサービス側でログストリームを監視・発報する構成とした。 |

## 3. システムアーキテクチャ構成図

```mermaid
graph TB
    Admin[運用担当者 / iPhoneメール]
    
    subgraph AWS Cloud [AWS Cloud - ap-northeast-1]
        SSM[Systems Manager<br>Session Manager]
        SM[Secrets Manager<br>DB認証情報]
        CW[CloudWatch Logs / Alarm<br>ERROR検知・発報]
        SNS[Amazon SNS<br>メール通知]
        
        subgraph VPC [VPC: 10.3.0.0/16 - IGW / NAT Gateway なし]
            subgraph PrivateSubnet [Private Subnet: 10.3.1.0/24 完全閉域網]
                VPCE[VPC Endpoints x 5<br>ssm / ssmmessages / ec2messages<br>secretsmanager / logs]
                EC2[EC2: Amazon Linux 2023<br>パブリックIPなし / 外部通信遮断]
            end
        end
    end

    Admin -->|ブラウザ接続| SSM
    SSM -->|HTTPS:443| VPCE
    VPCE -->|内部通信のみ| EC2
    EC2 -->|閉域経由で認証情報取得| VPCE
    VPCE -.-> SM
    EC2 -->|閉域経由でログ転送| VPCE
    VPCE -.-> CW
    CW -->|閾値超過で発報| SNS
    SNS -->|3分以内に通知| Admin
```



4. 検証結果と障害切り分けの記録


① 閉域網からの秘密情報取得とネットワーク遮断の検証

Session Manager で閉域網EC2へ接続し、外部インターネットへの通信が遮断された状態のまま、VPCエンドポイント経由で Secrets Manager から認証情報を取得できることを確認しました。
<img width="1509" height="735" alt="FireShot Capture 747 - i-0aed62044a33a55a1 session - Session Manager - システムマネージャー - New Pr_ -  562984408789-qirshxud ap-northeast-1 console aws amazon com" src="https://github.com/user-attachments/assets/c5262c01-d379-4dad-a57d-f1adc5228b9e" />

<img width="1509" height="735" alt="FireShot Capture 748 - i-0aed62044a33a55a1 session - Session Manager - システムマネージャー - New Pr_ -  562984408789-qirshxud ap-northeast-1 console aws amazon com" src="https://github.com/user-attachments/assets/fd8bae59-3208-49d2-a51d-db0d7375c69b" />



### ② 通信不具合時の切り分け観点と実機確認
閉域網環境でAWSサービスへ接続できない場合、原因候補は大きく **①DNS名前解決（プライベートDNS有効化漏れ） ②セキュリティグループ（443番ポート許可漏れ） ③VPCエンドポイントの配置 ④IAMロールの権限不足** の4点に分かれます。本検証では以下を実機コマンドで切り分け確認しました。

* **外部通信遮断の確認：** `curl -I -m 3 https://google.com` がタイムアウトすることを確認し、外部経路がないことを証明。
* **権限の確認：** `aws sts get-caller-identity` により、EC2に意図した最小権限IAMロール（`prod-closed-ec2-ops-role`）がアタッチされていることを確認。
* **コマンド入力時のトラブル切り分け：** ログ送信時、複数行コマンドの改行コードにより標準入力待ちで処理が停止する事象が発生。`Ctrl+C` で中断後、単一行コマンドへ切り分けて実行することで正常送信を完了させた。

### ③ 異常ログ（`ERROR`）送信から自動検知・メール通知の計測結果
* **検証内容：** `aws logs put-log-events` コマンドにて `ERROR: Batch job queue hold timeout` を送信。
* **計測結果：** ログ送信から **約1分30秒後** に CloudWatch アラーム（`prod-batch-error-alarm`）が `In alarm` 状態へ遷移し、SNS経由で指定メールアドレスへ警告メールが着信。**目標要件（MTTD 3分以内）を達成**した。
<img width="1509" height="735" alt="FireShot Capture 752 - i-0aed62044a33a55a1 session - Session Manager - システムマネージャー - New Pr_ -  562984408789-qirshxud ap-northeast-1 console aws amazon com" src="https://github.com/user-attachments/assets/5a70925f-3379-4631-bd96-486e2d0b55e0" />
<img width="590" height="1278" alt="IMG_8709" src="https://github.com/user-attachments/assets/eca474a6-c286-4580-af48-8fe44ffd5fa7" />
<img width="590" height="1278" alt="IMG_8710" src="https://github.com/user-attachments/assets/1d9b9128-cc58-489d-9e15-7dd06d155496" />
<img width="590" height="1278" alt="IMG_8711" src="https://github.com/user-attachments/assets/0e6f4dc0-8283-4686-ad15-226cddbe72db" />
<img width="590" height="1278" alt="IMG_8712" src="https://github.com/user-attachments/assets/bbe270c8-17b2-42d4-98fc-f5417dc3590b" />


## 5. コスト見積もりと実績

東京リージョン（`ap-northeast-1`）の料金体系に基づく見積もりと、本検証（稼働時間 約1時間後に `terraform destroy` で完全削除）の実績は以下の通りです。

| リソース名 | 単価目安（東京リージョン） | 1時間あたりの見積もり | 検証実績（約1時間稼働） |
| :--- | :--- | :--- | :--- |
| **Interface型 VPCエンドポイント × 5** | $0.014 / 時間 × 5個 | 約 $0.070（約10.5円） | 約11円 |
| **EC2（t3.micro）** | $0.0136 / 時間 × 1台 | 約 $0.014（約2.1円） | 約2円 |
| **Secrets Manager（1シークレット）** | $0.40 / 月（日割り約$0.013） | 約 $0.001（約0.1円） | 約1円 |
| **CloudWatch Logs / Alarm / SNS** | 無料枠内（リクエスト微小） | $0.000（0円） | 0円 |
| **合計** | — | **約13円 / 時間（要件15円以内クリア）** | **約14円（破棄済みのため以降0円）** |

## 6. AWS Well-Architected フレームワーク観点での振り返りと今後の課題

* **セキュリティ（Security）：** パブリックIP排除・VPCエンドポイント採用・Secrets Manager分離により高い水準を達成。今後は KMS カスタマーマネージドキー（CMK）によるログ・シークレットの暗号化強化を課題とする。
* **信頼性（Reliability）：** 検証コスト優先のためシングルAZ構成とした。本番適用時はサブネットとVPCエンドポイントを2AZ（1a/1c）化し、片系AZ障害時のフェイルオーバー試験を実施する。
* **運用上の優秀性（Operational Excellence）：** 手動コマンドではなく Terraform による再現性を確保し、ログ検知〜メール通知まで自動化した。今後は **GitHub Actions ＋ OIDC認証** を導入し、PR作成時の `terraform plan` や `tfsec` による静的セキュリティ検査を自動化するCI/CDパイプラインへ拡張する。
* **コスト最適化（Cost Optimization）：** 高額な NAT Gateway を避け、不要時は `terraform destroy` で即座に破棄できる構成とすることで検証コストを15円以内に抑えた。
