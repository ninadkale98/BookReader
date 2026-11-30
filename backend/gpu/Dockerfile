# Fish Drama 3 server image: the SGLang-Omni CUDA image + sglang-omni[fishaudio] pre-installed in /opt/omni,
# so a GPU pod doesn't spend minutes (and fail on flaky hosts) installing ~300 packages at boot.
FROM hongccc/sglang-omni:dev
ENV UV_HTTP_TIMEOUT=300 UV_HTTP_RETRIES=8
# sglang-omni 0.2.0's [fishaudio] extra pins protobuf<3.20 against sglang's cutlass (protobuf>=4.21) → override
RUN echo "protobuf>=4.21.12" > /tmp/overrides.txt \
 && uv venv /opt/omni -p 3.12 \
 && VIRTUAL_ENV=/opt/omni uv pip install --prerelease=allow --override /tmp/overrides.txt \
      "sglang-omni[fishaudio]==0.2.0" "huggingface_hub[hf_transfer]" \
 && /opt/omni/bin/python -c "import sglang_omni, audiotools; print('imports ok')" \
 && rm -rf /root/.cache /tmp/overrides.txt
COPY drama3_boot.sh /opt/drama3_boot.sh
