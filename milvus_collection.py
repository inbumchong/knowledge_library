"""지식 도서관 Milvus 컬렉션 정의 v2 초안 (2026-12-23). Milvus 2.5 이상을 가정한다."""
from pymilvus import DataType, Function, FunctionType, MilvusClient

COLLECTION = "knowledge_unit_v1"
ALIAS = "knowledge_unit"  # 검색은 항상 별칭으로 한다. 임베딩 모델을 바꾸면 새 컬렉션을 만들고 별칭만 옮긴다.

NODE_COLLECTION = "taxonomy_node_v1"
NODE_ALIAS = "taxonomy_node"
ENTITY_COLLECTION = "entity_v1"
ENTITY_ALIAS = "entity"

KOREAN_ANALYZER = {
    "tokenizer": {"type": "lindera", "dict_kind": "ko-dic"},
    "filter": ["removepunct"],
}


def create_collection(client: MilvusClient, dense_dim: int, analyzer: dict = KOREAN_ANALYZER) -> None:
    schema = client.create_schema(auto_id=False, enable_dynamic_field=False)
    schema.add_field("unit_id", DataType.VARCHAR, max_length=36, is_primary=True)
    schema.add_field("item_id", DataType.VARCHAR, max_length=36)
    schema.add_field("root_item_id", DataType.VARCHAR, max_length=36)
    schema.add_field("unit_kind", DataType.VARCHAR, max_length=32)  # packet, item, row, document(요약)
    schema.add_field("item_type", DataType.VARCHAR, max_length=32)
    schema.add_field("scope", DataType.VARCHAR, max_length=32)  # repository, enterprise
    schema.add_field(
        "repository_ids", DataType.ARRAY, element_type=DataType.VARCHAR, max_capacity=1024, max_length=64
    )
    schema.add_field("is_current", DataType.BOOL)
    schema.add_field("ignorable", DataType.BOOL)
    schema.add_field("metadata_allowed", DataType.BOOL)
    # 길이 단위는 글자가 아니라 바이트다. 한글은 한 글자가 3바이트다.
    schema.add_field(
        "search_text", DataType.VARCHAR, max_length=65535, enable_analyzer=True, analyzer_params=analyzer
    )
    schema.add_field("dense", DataType.FLOAT_VECTOR, dim=dense_dim)
    schema.add_field("sparse", DataType.SPARSE_FLOAT_VECTOR)
    schema.add_field("synced_at", DataType.INT64)
    schema.add_function(
        Function(
            name="search_text_bm25",
            function_type=FunctionType.BM25,
            input_field_names=["search_text"],
            output_field_names=["sparse"],
        )
    )

    index_params = client.prepare_index_params()
    index_params.add_index("dense", index_type="AUTOINDEX", metric_type="COSINE")
    index_params.add_index("sparse", index_type="SPARSE_INVERTED_INDEX", metric_type="BM25")

    client.create_collection(COLLECTION, schema=schema, index_params=index_params)
    client.create_alias(COLLECTION, ALIAS)


def create_node_collection(client: MilvusClient, dense_dim: int) -> None:
    """분류의 설명을 담는다. 탐색을 시작할 분류와, 다른 저장소의 비슷한 분류를 찾는 데 쓴다."""
    schema = client.create_schema(auto_id=False, enable_dynamic_field=False)
    schema.add_field("node_id", DataType.VARCHAR, max_length=36, is_primary=True)
    schema.add_field("repository_id", DataType.VARCHAR, max_length=64)
    schema.add_field("depth", DataType.INT8)
    schema.add_field("dense", DataType.FLOAT_VECTOR, dim=dense_dim)
    schema.add_field("synced_at", DataType.INT64)

    index_params = client.prepare_index_params()
    index_params.add_index("dense", index_type="AUTOINDEX", metric_type="COSINE")

    client.create_collection(NODE_COLLECTION, schema=schema, index_params=index_params)
    client.create_alias(NODE_COLLECTION, NODE_ALIAS)


def create_entity_collection(client: MilvusClient, dense_dim: int) -> None:
    """객체의 이름과 설명을 담는다. 표기가 전혀 다른 같은 객체를 찾는 데 쓴다."""
    schema = client.create_schema(auto_id=False, enable_dynamic_field=False)
    schema.add_field("entity_id", DataType.VARCHAR, max_length=36, is_primary=True)
    schema.add_field("entity_type", DataType.VARCHAR, max_length=64)
    schema.add_field("dense", DataType.FLOAT_VECTOR, dim=dense_dim)
    schema.add_field("synced_at", DataType.INT64)

    index_params = client.prepare_index_params()
    index_params.add_index("dense", index_type="AUTOINDEX", metric_type="COSINE")

    client.create_collection(ENTITY_COLLECTION, schema=schema, index_params=index_params)
    client.create_alias(ENTITY_COLLECTION, ENTITY_ALIAS)
