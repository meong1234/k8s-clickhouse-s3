OBJECTSTORE := kubernetes/analytics/objectstore/local

.PHONY: objectstore-setup verify-reader-access

objectstore-setup: images-ready
	$(call ensure-secret,objectstore-credentials,MINIO_ROOT_USER=localadmin,MINIO_ROOT_PASSWORD)
	$(call ensure-secret,s3-writer,AWS_ACCESS_KEY_ID=writer,AWS_SECRET_ACCESS_KEY)
	$(call ensure-secret,s3-reader,AWS_ACCESS_KEY_ID=reader,AWS_SECRET_ACCESS_KEY)
	$(KUBECTL) apply -k $(OBJECTSTORE)
	$(KUBECTL) rollout status statefulset/objectstore --timeout=5m
	$(call run-job,$(KUBECTL) create -f $(OBJECTSTORE)/provision-bucket.job.yaml -o name,6m)

verify-reader-access:
	$(call run-job,$(KUBECTL) create -f $(OBJECTSTORE)/verify-reader-access.job.yaml -o name,2m)
